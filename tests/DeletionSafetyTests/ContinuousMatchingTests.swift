import XCTest
@testable import DeletionSafety

actor MatchingPhotoFixture: ForwardPhotoSource {
    var versions: [String:String]
    var resources: [String:[ForwardResourceFingerprint]] = [:]
    var deleted: Set<String> = []
    var hashes: [Set<String>] = []
    var fullReads = 0
    var incrementalReads = 0
    var failure = false
    var changeWhileHashing = false
    var burstCompanions: Set<String> = []
    func setBurstCompanions(_ ids: Set<String>) {burstCompanions = ids}
    func burstCompanionIDs(for sourceIDs: Set<String>) throws -> Set<String> {
        if failure {throw TestFault.permission}
        return burstCompanions.intersection(sourceIDs)
    }
    init(ids: [String] = ["A","anchor"]) { versions = Dictionary(uniqueKeysWithValues: ids.map {($0,"v1")}) }
    func inventory(since token: Data?) throws -> ForwardInventory {
        fullReads += 1;return try current()
    }
    func matchingInventory(since token: Data, knownIDs: Set<String>, signatures: [String:String]) throws -> ForwardInventory {
        incrementalReads += 1;return try current()
    }
    func current() throws -> ForwardInventory {
        if failure {throw TestFault.permission}
        return ForwardInventory(ids:Set(versions.keys),deletedIDs:deleted,token:Data([1]),signatures:versions)
    }
    func fingerprints(for sourceIDs: Set<String>) throws -> [ForwardResourceFingerprint] {
        if failure {throw TestFault.permission}
        hashes.append(sourceIDs)
        let output = sourceIDs.sorted().flatMap {resources[$0] ?? [ForwardResourceFingerprint(sourceID:$0,role:"original",checksum:$0 + "-" + versions[$0]!)]}
        if changeWhileHashing, let id = sourceIDs.sorted().first {versions[id] = "changed-during-hash"}
        return output
    }
    func add(_ id:String, version:String = "v1") {versions[id] = version;deleted.remove(id)}
    func remove(_ id:String) {versions.removeValue(forKey:id);deleted.insert(id)}
    func removeWithoutDeletionEvidence(_ id:String) {versions.removeValue(forKey:id)}
    func setResources(_ id:String, _ entries:[ForwardResourceFingerprint]) {resources[id] = entries}
    func configure(failure:Bool = false, changeWhileHashing:Bool = false) {self.failure = failure;self.changeWhileHashing = changeWhileHashing}
    func hashHistory() -> [Set<String>] {hashes}
    func reads() -> (Int,Int) {(fullReads,incrementalReads)}
}

actor MatchingServerFixture: ForwardImmichConnection {
    nonisolated let serverIdentity = "https://test.invalid/api"
    var owner = "owner"
    var matches: [ForwardResourceFingerprint.Key] = []
    var available: [String:String] = [:]
    var writes = 0
    var failure = false
    var wrongMapping = false
    var delayNanoseconds: UInt64 = 0
    func context() async throws -> (ownerID:String,trashDays:Int) {
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds:delayNanoseconds) }
        if failure {throw TestFault.network};return(owner,30)
    }
    func publish(_ checksum:String, id:String) {available[checksum] = id}
    func configure(failure:Bool = false, wrongMapping:Bool = false) {self.failure = failure;self.wrongMapping = wrongMapping}
    func setOwner(_ value:String) {owner = value}
    func setDelay(nanoseconds:UInt64) {delayNanoseconds = nanoseconds}
    func match(sourceID:String,role:String,checksum:String) throws -> ForwardResourceMapping? {
        if failure {throw TestFault.network}
        matches.append(.init(sourceID:sourceID,role:role,checksum:checksum))
        guard let id = available[checksum] else{return nil}
        return ForwardResourceMapping(sourceID:sourceID,role:wrongMapping ? "wrong-role" : role,remoteID:id,checksum:checksum,livePhotoVideoID:nil,managed:true)
    }
    func asset(_ id:String) throws -> ForwardRemoteAsset {
        guard let checksum = available.first(where:{$0.value == id})?.key else{throw TestFault.network}
        return ForwardRemoteAsset(id:id,ownerID:owner,checksum:checksum,libraryID:nil,isTrashed:false,livePhotoVideoID:nil)
    }
    func trash(_ id:String) {writes += 1}
    func restore(_ id:String) {writes += 1}
    func trace() -> [ForwardResourceFingerprint.Key] {matches}
    func writeCount() -> Int {writes}
}

final class ContinuousMatchingTests:XCTestCase {
    func fixture(ids:[String] = ["A","anchor"]) async throws -> (ForwardSyncService,DeletionSafetyController,MemorySafetyStore,MatchingPhotoFixture,MatchingServerFixture) {
        let store = MemorySafetyStore();let safety = try DeletionSafetyController(store:store)
        let photos = MatchingPhotoFixture(ids:ids);let api = MatchingServerFixture()
        let service = ForwardSyncService(safety:safety,photos:photos,api:api)
        try await service.enroll();return(service,safety,store,photos,api)
    }
    func testLatePhoneUploadReusesPersistedHashWithoutExportingAgain() async throws {
        let (service,safety,store,photos,api) = try await fixture();let t = Date()
        _ = try await service.synchronizeMatching(now:t)
        let exports = await photos.hashHistory()
        await api.publish("A-v1",id:"phone-A")
        let restarted = try DeletionSafetyController(store:store)
        let resumed = ForwardSyncService(safety:restarted,photos:photos,api:api)
        _ = try await resumed.synchronizeMatching(now:t.addingTimeInterval(301))
        let after = await photos.hashHistory();XCTAssertEqual(after,exports)
        XCTAssertEqual(store.state.catalog?.mappings.first?.remoteID,"phone-A")
        XCTAssertEqual(store.state.catalog?.mappings.first?.managed,true)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
        _ = safety
    }
    func testNewAssetOnlyHashesNewSourceAndUnchangedSourcesAreNotReRead() async throws {
        let (service,_,_,photos,_) = try await fixture();let t = Date()
        _ = try await service.synchronizeMatching(now:t)
        await photos.add("B")
        _ = try await service.synchronizeMatching(now:t.addingTimeInterval(10))
        let history = await photos.hashHistory();XCTAssertEqual(history,[Set(["A","anchor"]),Set(["B"])])
        let reads = await photos.reads();XCTAssertEqual(reads.0,2) // enrollment + first full inventory
        XCTAssertGreaterThan(reads.1,0)
    }
    func testEditOnlyRehashesChangedAssetAndRetainsHistoricalMapping() async throws {
        let (service,_,store,photos,api) = try await fixture();let t = Date()
        await api.publish("A-v1",id:"old")
        _ = try await service.synchronizeMatching(now:t)
        await photos.add("A",version:"v2");await api.publish("A-v2",id:"new")
        _ = try await service.synchronizeMatching(now:t.addingTimeInterval(10))
        let history = await photos.hashHistory();XCTAssertEqual(history.last,Set(["A"]))
        XCTAssertEqual(Set(store.state.catalog!.mappings.map(\.remoteID)),["old","new"])
    }
    func testCachedPendingRetriesRespectDeadlineWithoutHashing() async throws {
        let (service,_,_,photos,api) = try await fixture();let t = Date()
        let first = try await service.synchronizeMatching(now:t)
        let calls = await api.trace();let exports = await photos.hashHistory()
        for offset in [1.0,30.0,100.0,299.0] {_ = try await service.synchronizeMatching(now:t.addingTimeInterval(offset))}
        let after = await api.trace();let afterExports = await photos.hashHistory()
        XCTAssertEqual(after,calls);XCTAssertEqual(afterExports,exports)
        XCTAssertEqual(first.nextAttemptAt!.timeIntervalSince(t),300,accuracy:1)
    }
    func testRepeatedMissesBackOffToOneHour() async throws {
        let (service,_,_,photos,_) = try await fixture();var now = Date()
        var result = try await service.synchronizeMatching(now:now)
        for _ in 0..<8 {now = result.nextAttemptAt!;result = try await service.synchronizeMatching(now:now)}
        XCTAssertEqual(result.retryDelay,3600)
        XCTAssertEqual(result.nextAttemptAt!.timeIntervalSince(now),3600,accuracy:1)
        let exports = await photos.hashHistory();XCTAssertEqual(exports.count,1)
    }
    func testBatteryPolicyDefersNewHashesButCanMatchCachedPending() async throws {
        let (service,_,store,photos,api) = try await fixture();let t = Date()
        _ = try await service.synchronizeMatching(now:t)
        await photos.add("B");await api.publish("A-v1",id:"phone-A")
        let result = try await service.synchronizeMatching(allowHashing:false,now:t.addingTimeInterval(301))
        let hashes = await photos.hashHistory();XCTAssertEqual(hashes.count,1)
        XCTAssertNil(result.indexedSignatures["B"])
        XCTAssertEqual(store.state.catalog?.mappings.first?.remoteID,"phone-A")
    }
    func testBackgroundHashBatchIsBounded() async throws {
        let (service,_,store,photos,_) = try await fixture(ids:(0..<100).map {String(format:"source-%03d",$0)})
        _ = try await service.synchronizeMatching()
        let hashes = await photos.hashHistory();XCTAssertEqual(hashes.count,1)
        XCTAssertEqual(hashes[0].count,ForwardMatchingState.initialSourceBatchSize)
        XCTAssertEqual(store.state.catalog?.matching?.indexedSignatures.count,ForwardMatchingState.initialSourceBatchSize)
    }
    func testBackgroundNetworkBatchIsBoundedAndPendingWorkRotates() async throws {
        let ids = (0..<10).map {"source-\($0)"}
        let (service,_,_,photos,api) = try await fixture(ids:ids);let t = Date()
        for id in ids {await photos.setResources(id,(0..<5).map {ForwardResourceFingerprint(sourceID:id,role:"role-\($0)",checksum:id + "-\($0)")})}
        _ = try await service.synchronizeMatching(now:t)
        let first = await api.trace();XCTAssertEqual(first.count,50)
        _ = try await service.synchronizeMatching(now:t.addingTimeInterval(301))
        let all = await api.trace();XCTAssertEqual(all.count,75)
        _ = try await service.synchronizeMatching(now:t.addingTimeInterval(901))
        let rotated = await api.trace();XCTAssertEqual(rotated.count,100)
        XCTAssertTrue(Set(all.suffix(25)).isDisjoint(with:Set(rotated.suffix(25))))
        let hashes = await photos.hashHistory();XCTAssertEqual(hashes.count,1)
    }
    func testNewPhotoDoesNotPostponeOlderPendingRetryDeadline() async throws {
        let (service,_,_,photos,_) = try await fixture();let t = Date()
        _ = try await service.synchronizeMatching(now:t)
        await photos.add("B")
        let next = try await service.synchronizeMatching(now:t.addingTimeInterval(100))
        XCTAssertEqual(next.nextAttemptAt!.timeIntervalSince(t),300,accuracy:1)
    }
    func testRetryBackoffStartsAfterSlowBatchCompletes() async throws {
        let (service,_,_,_,api) = try await fixture()
        await api.setDelay(nanoseconds:200_000_000)
        let started = Date()
        let result = try await service.synchronizeMatching(now:started)
        XCTAssertGreaterThanOrEqual(result.lastCompletedAt!.timeIntervalSince(started),0.3)
        XCTAssertGreaterThanOrEqual(result.nextAttemptAt!.timeIntervalSince(started),300.3)
    }
    func testPermissionFailurePausesDeletionAndDoesNotCommitCache() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        try await safety.setEnabled(true);await photos.configure(failure:true)
        do {_ = try await service.synchronizeMatching();XCTFail()}catch{}
        XCTAssertNotNil(store.state.pausedReason);XCTAssertNil(store.state.catalog?.matching?.lastCompletedAt)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
    }
    func testSnapshotChangeDuringHashingCannotCreateMapping() async throws {
        let (service,_,store,photos,api) = try await fixture()
        await photos.configure(changeWhileHashing:true);await api.publish("A-v1",id:"remote")
        do {_ = try await service.synchronizeMatching();XCTFail()}catch{XCTAssertEqual(error as? DeletionSafetyError,.matchingSourceChanged)}
        XCTAssertTrue(store.state.catalog!.mappings.isEmpty)
        let calls = await api.trace();XCTAssertTrue(calls.isEmpty)
    }
    func testAccountChangeAndMalformedMappingCannotBeAdopted() async throws {
        for wrongMapping in [true,false] {
            let (service,_,store,_,api) = try await fixture()
            await api.publish("A-v1",id:"remote")
            if wrongMapping {await api.configure(wrongMapping:true)}else{await api.setOwner("other")}
            do {_ = try await service.synchronizeMatching();XCTFail()}catch{}
            XCTAssertTrue(store.state.catalog!.mappings.isEmpty);XCTAssertNotNil(store.state.pausedReason)
        }
    }
    func testMatchingAutomaticallyManagesVerifiedResourcesButKeepsDeletionDisabled() async throws {
        let (service,_,store,_,api) = try await fixture()
        await api.publish("A-v1",id:"phone-A")
        try await service.automaticRun()
        XCTAssertFalse(store.state.enabled)
        XCTAssertEqual(store.state.catalog!.mappings.first?.managed,true)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
    }
    func testMatchingCannotWashOutBulkDeletionEvidence() async throws {
        let ids = (0..<20).map {"source-\($0)"}
        let (service,safety,store,photos,_) = try await fixture(ids:ids)
        for id in ids.prefix(15) {await photos.remove(id)}
        _ = try await service.synchronizeMatching()
        let preview = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertTrue(preview.plan.reasons.contains("短时间累计删除数量或比例超限"))
        XCTAssertEqual(store.state.catalog?.recentDeletedCount,15)
        _ = safety
    }
    func testSourceChangeDebounceCoalescesBurstsAndHasMaximumDelay() {
        let t = Date();var schedule = ForwardChangeDebouncer()
        XCTAssertEqual(schedule.deadline(now:t),t.addingTimeInterval(3))
        XCTAssertEqual(schedule.deadline(now:t.addingTimeInterval(2)),t.addingTimeInterval(5))
        XCTAssertEqual(schedule.deadline(now:t.addingTimeInterval(29)),t.addingTimeInterval(30))
        schedule.reset();XCTAssertEqual(schedule.deadline(now:t.addingTimeInterval(100)),t.addingTimeInterval(103))
    }
    func testEditedAssetCannotMatchUsingObsoleteCacheWhileHashingDeferred() async throws {
        let (service,_,store,photos,api) = try await fixture();let t = Date()
        _ = try await service.synchronizeMatching(now:t)
        await photos.add("A",version:"v2");await api.publish("A-v1",id:"obsolete")
        _ = try await service.synchronizeMatching(allowHashing:false,now:t.addingTimeInterval(301))
        XCTAssertFalse(store.state.catalog!.mappings.contains(where:{$0.remoteID == "obsolete"}))
        let hashes = await photos.hashHistory();XCTAssertEqual(hashes.count,1)
    }

    func testNewPhotoHasPriorityOverInitialLibraryIndexBacklog() async throws {
        let (service,_,_,photos,_) = try await fixture(ids:(0..<100).map {String(format:"source-%03d",$0)})
        let t = Date();_ = try await service.synchronizeMatching(now:t)
        await photos.add("zz-latest")
        _ = try await service.synchronizeMatching(now:t.addingTimeInterval(10))
        let hashes = await photos.hashHistory()
        XCTAssertEqual(hashes.last?.count,ForwardMatchingState.initialSourceBatchSize)
        XCTAssertTrue(hashes.last!.contains("zz-latest"))
    }

    func testBothSwitchesOffPerformNoAutomaticReadsOrWrites() async throws {
        let (service,_,_,photos,api) = try await fixture()
        try await service.setMatchingEnabled(false)
        let beforeReads = await photos.reads();let beforeAPI = await api.trace()
        try await service.automaticRun()
        let afterReads = await photos.reads();let afterAPI = await api.trace()
        XCTAssertEqual(beforeReads.0,afterReads.0);XCTAssertEqual(beforeReads.1,afterReads.1)
        XCTAssertEqual(beforeAPI,afterAPI)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
    }

}
