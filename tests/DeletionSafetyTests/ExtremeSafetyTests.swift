import XCTest
@testable import DeletionSafety

final class ExtremeSafetyTests:XCTestCase {
    let scope = DeletionScope(server:"https://test.invalid/api",ownerID:"owner",libraryID:"test")
    func observation(_ targets:[DeletionTarget], now:Date, count:Int = 50000, current:Int = 49999) -> DeletionObservation {
        DeletionObservation(scope:scope,observedAt:now,baselineCount:count,currentCount:current,targets:targets,
          fullyAuthorized:true,libraryAvailable:true,scanComplete:true,hasDeletionEvidence:true,
          trashEnabled:true,trashDays:30,errors:[])
    }
    func testTwentyThousandDeletionsFreezeWithoutStartingAnyRequest() async throws {
        let t = Date();let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        try await engine.setEnabled(true)
        let targets = (0..<20000).map {DeletionTarget(sourceIDs:["s-\($0)"],remoteID:"r-\($0)",checksum:"h")}
        let observed = observation(targets,now:t)
        let plan = try await engine.preview(observed,now:t)
        XCTAssertEqual(plan.sourceCount,20000);XCTAssertFalse(plan.reasons.isEmpty)
        let backend = FakeDeletionBackend(observed)
        do {try await engine.execute(planID:plan.id,backend:backend,clock:{t});XCTFail()}catch{}
        let calls = await backend.trace();XCTAssertTrue(calls.isEmpty)
    }
    func testThousandResourceVariantsCannotHideBehindOneLogicalPhoto() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        let targets = (0..<1000).map {DeletionTarget(sourceIDs:["one-photo"],remoteID:"r-\($0)",checksum:"h")}
        let plan = try await engine.preview(observation(targets,now:t),now:t)
        XCTAssertEqual(plan.sourceCount,1);XCTAssertTrue(plan.reasons.contains("24 小时远端资源累计超限"))
    }
    func testHundredConcurrentRequestsCannotDuplicateDelete() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore());try await engine.setEnabled(true)
        let observed = observation([DeletionTarget(sourceIDs:["A"],remoteID:"remote",checksum:"h")],now:t)
        let plan = try await engine.preview(observed,now:t);let backend = FakeDeletionBackend(observed)
        await withTaskGroup(of:Void.self) { group in
            for _ in 0..<100 {group.addTask {try? await engine.execute(planID:plan.id,backend:backend,clock:{t})}}
        }
        let calls = await backend.trace();XCTAssertEqual(calls.filter{$0.hasPrefix("trash:")}.count,1)
    }
    func testEveryCombinationOfHealthFlagsFailsClosedExceptFullyHealthy() async throws {
        let t = Date()
        for mask in 0..<32 {
            let engine = try DeletionSafetyController(store:MemorySafetyStore())
            let observed = DeletionObservation(scope:scope,observedAt:t,baselineCount:1000,currentCount:999,
              targets:[DeletionTarget(sourceIDs:["A"],remoteID:"remote",checksum:"h")],
              fullyAuthorized:mask & 1 != 0,libraryAvailable:mask & 2 != 0,scanComplete:mask & 4 != 0,
              hasDeletionEvidence:mask & 8 != 0,trashEnabled:mask & 16 != 0,trashDays:30,errors:[])
            do {_ = try await engine.preview(observed,now:t);XCTAssertEqual(mask,31)}
            catch {XCTAssertNotEqual(mask,31)}
        }
    }
    func testTenThousandUncertainOrFailedRequestsStillConsumeRollingBudget() async throws {
        let t = Date();let store = MemorySafetyStore()
        store.state.operations = (0..<10000).map {i in
            DeletionOperation(planID:UUID(),scope:scope,target:DeletionTarget(sourceIDs:["old-\(i)"],remoteID:"old-\(i)",checksum:"h"),
              requestedAt:t.addingTimeInterval(-60),status:.trashNotApplied)
        }
        let engine = try DeletionSafetyController(store:store)
        let plan = try await engine.preview(observation([DeletionTarget(sourceIDs:["new"],remoteID:"new",checksum:"h")],now:t),now:t)
        XCTAssertTrue(plan.reasons.contains("短时间累计删除数量或比例超限"))
        XCTAssertTrue(plan.reasons.contains("24 小时累计删除数量或比例超限"))
    }
    func testTenThousandMissingReferencesCannotDeleteOneStillReferencedAsset() throws {
        var catalog = ForwardSyncCatalog(scope:scope,baselineCount:10001,token:Data([1]),currentIDs:["live"],lastHealthyAt:Date())
        catalog.mappings = (0..<10000).map {i in ForwardResourceMapping(sourceID:"gone-\(i)",role:"original",remoteID:"shared",checksum:"h",livePhotoVideoID:nil,managed:true)}
        catalog.mappings.append(ForwardResourceMapping(sourceID:"live",role:"original",remoteID:"shared",checksum:"h",livePhotoVideoID:nil,managed:true))
        catalog.knownDeletedIDs = Set((0..<10000).map{"gone-\($0)"})
        let actions = try catalog.plan(remotes:["shared":ForwardRemoteAsset(id:"shared",ownerID:"owner",checksum:"h",libraryID:nil,isTrashed:false,livePhotoVideoID:nil)],operations:[])
        XCTAssertTrue(actions.trash.isEmpty)
    }
    func testExtremeNumericBaselinesDoNotOverflowWindowLimit() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        var limits = DeletionLimits();limits.perRunFraction = 1;limits.perWindowFraction = 1;limits.perDayFraction = 1
        let targets = (0..<26).map {DeletionTarget(sourceIDs:["s-\($0)"],remoteID:"r-\($0)",checksum:"h")}
        let plan = try await engine.preview(observation(targets,now:t,count:Int.max,current:Int.max),limits:limits,now:t)
        XCTAssertTrue(plan.reasons.contains("短时间累计删除数量或比例超限"))
    }

    func testClockJumpCannotSilentlyResetRollingWindow() async throws {
        let now = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        _ = try await engine.preview(observation([],now:now),now:now)
        let future = now.addingTimeInterval(86401)
        do {_ = try await engine.preview(observation([],now:future),now:future);XCTFail("clock jump accepted")}
        catch {XCTAssertEqual(error as? DeletionSafetyError,.clockMovedBackwards)}
    }

}
