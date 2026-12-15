import XCTest
@testable import DeletionSafety

final class ManualMatchingRetryTests:XCTestCase {
    func testContinueImmediatelyRetriesCachedPendingWithoutRehashingOrPostponingAutomaticDeadline() async throws {
        let (service,_,store,photos,api) = try await ContinuousMatchingTests().fixture()
        _ = try await service.synchronizeMatching()
        let deadline = store.state.catalog!.matching!.nextAttemptAt
        let before = await api.trace().count;let hashes = await photos.hashHistory()
        await api.publish("A-v1",id:"uploaded-now")
        try await service.continueMatching(allowHashing:false)
        let after = await api.trace().count;let afterHashes = await photos.hashHistory()
        XCTAssertGreaterThan(after,before)
        XCTAssertEqual(afterHashes,hashes)
        XCTAssertEqual(store.state.catalog!.mappings.first?.remoteID,"uploaded-now")
        XCTAssertEqual(store.state.catalog!.matching!.nextAttemptAt,deadline)
        XCTAssertFalse(store.state.enabled)
    }
    func testManualRetryKeepsBatchLimitInAutoAndHighPerformanceModes() async throws {
        for high in [false,true] {
            let ids = (0..<80).map {"source-\($0)"}
            let (service,safety,store,photos,api) = try await ContinuousMatchingTests().fixture(ids:ids)
            for _ in 0..<5 {_ = try await service.synchronizeMatching()}
            try await safety.setHighPerformance(high)
            let before = await api.trace().count;let hashes = await photos.hashHistory()
            for id in ids {await api.publish(id+"-v1",id:"remote-"+id)}
            try await service.continueMatching(allowHashing:false)
            let after = await api.trace().count;let afterHashes = await photos.hashHistory()
            XCTAssertGreaterThan(after,before)
            XCTAssertLessThanOrEqual(after-before,high ? ForwardMatchingState.initialLookupBatchSize:ForwardMatchingState.lookupBatchSize)
            XCTAssertEqual(afterHashes,hashes)
            XCTAssertFalse(store.state.enabled)
        }
    }
    func testManualRetryNeverAcknowledgesDeletionPause() async throws {
        let (service,safety,store,_,api) = try await ContinuousMatchingTests().fixture()
        _ = try await service.synchronizeMatching()
        try await safety.stop()
        let reason = store.state.pausedReason
        await api.publish("A-v1",id:"uploaded-now")
        try await service.continueMatching(allowHashing:false)
        XCTAssertEqual(store.state.catalog!.mappings.first?.remoteID,"uploaded-now")
        XCTAssertEqual(store.state.pausedReason,reason)
        XCTAssertFalse(store.state.enabled)
        let writes = await api.writeCount();XCTAssertEqual(writes,0)
    }
    func testRepeatedManualRetriesRotateWithoutChangingAutomaticBackoff() async throws {
        let (service,_,store,_,api) = try await ContinuousMatchingTests().fixture(ids:(0..<80).map {"source-\($0)"})
        for _ in 0..<5 {_ = try await service.synchronizeMatching()}
        let before = await api.trace().count
        let deadline = store.state.catalog!.matching!.nextAttemptAt
        try await service.continueMatching(allowHashing:false)
        let first = Array((await api.trace()).dropFirst(before))
        let middle = await api.trace().count
        try await service.continueMatching(allowHashing:false)
        let second = Array((await api.trace()).dropFirst(middle))
        XCTAssertFalse(first.isEmpty)
        XCTAssertTrue(Set(first).isDisjoint(with:Set(second)))
        XCTAssertEqual(store.state.catalog!.matching!.nextAttemptAt,deadline)
    }
}
