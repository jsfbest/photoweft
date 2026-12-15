import XCTest
@testable import DeletionSafety

final class PerformancePolicyTests:XCTestCase {
    func catalog(indexed:Int) -> ForwardSyncCatalog {
        let ids = Set((0..<100).map {"s-\($0)"})
        var c = ForwardSyncCatalog(scope:DeletionScope(server:"https://test.invalid/api",ownerID:"owner",libraryID:"library"),baselineCount:100,token:Data([1]),currentIDs:ids,lastHealthyAt:Date())
        var m = ForwardMatchingState()
        m.observedSignatures = Dictionary(uniqueKeysWithValues:ids.map {($0,"v1")})
        m.indexedSignatures = Dictionary(uniqueKeysWithValues:(0..<indexed).map {("s-\($0)","v1")})
        c.matching = m;return c
    }
    func testNinetyPercentThresholdAndRefreshCadence() {
        let below = catalog(indexed:89), at = catalog(indexed:90)
        XCTAssertTrue(below.matching!.usesHighPerformance(in:below));XCTAssertEqual(below.matching!.refreshInterval(in:below),1)
        XCTAssertFalse(at.matching!.usesHighPerformance(in:at));XCTAssertEqual(at.matching!.refreshInterval(in:at),10)
        XCTAssertEqual(at.matching!.continuationDelay(in:at,allowHashing:true),60)
        var forced = at;forced.matching!.forceHighPerformance = true
        XCTAssertTrue(forced.matching!.usesHighPerformance(in:forced));XCTAssertEqual(forced.matching!.continuationDelay(in:forced,allowHashing:true),1)
        var idle = catalog(indexed:100);idle.matching!.forceHighPerformance = true
        XCTAssertNil(idle.matching!.continuationDelay(in:idle,allowHashing:true))
    }
    func testModeChangeSurvivesStaleInFlightBatchSaveAndRestart() async throws {
        let store = MemorySafetyStore(), original = catalog(indexed:90)
        let engine = try DeletionSafetyController(store:store)
        try await engine.saveCatalog(original)
        try await engine.setHighPerformance(true)
        try await engine.saveCatalog(original)
        let restarted = try DeletionSafetyController(store:store)
        let state = await restarted.snapshot()
        XCTAssertEqual(state.catalog!.matching!.forceHighPerformance,true)
        XCTAssertEqual(state.catalog!.matching!.indexedSignatures,original.matching!.indexedSignatures)
        XCTAssertFalse(state.enabled)
    }
    func testPerformanceChangeWithoutCatalogReportsUnavailableInsteadOfBusy() async throws {
        let engine = try DeletionSafetyController(store:MemorySafetyStore())
        do {
            try await engine.setHighPerformance(true)
            XCTFail("Expected missing catalog to be rejected")
        } catch DeletionSafetyError.disabled {
        } catch {
            XCTFail("Expected disabled, got \(error)")
        }
    }
}
