import XCTest
@testable import DeletionSafety

extension ForwardSyncTests {
    func testReviewRestoreNotBlockedByUnindexedNewPhoto() async throws {
        let (service,safety,store,photos,api) = try await fixture()
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        try await service.automaticRun()
        XCTAssertEqual(store.state.operations.last?.status,.trashed)
        await photos.set(ids:["A","B","anchor","NEW"])
        try await service.automaticRun(allowHashing:false)
        let calls = await api.trace()
        XCTAssertTrue(calls.contains("restore:remote"), "Unrelated unindexed photo blocks restoration on battery")
        XCTAssertNil(store.state.pausedReason)
    }
    func testReviewCancelPreviewMustPreserveErrorPause() async throws {
        let (_,safety,store,_,_) = try await fixture()
        try await safety.setEnabled(true)
        await safety.reportFailure(URLError(.timedOut),stage:"review")
        XCTAssertNotNil(store.state.pausedReason)
        try await safety.cancelPlan()
        XCTAssertNotNil(store.state.pausedReason, "Discarding a preview cleared a network error latch while deletion stayed enabled")
        XCTAssertTrue(store.state.enabled)
    }
    func testReviewHistoricalTrashedAssetDoesNotNeedUnrelatedRead() async throws {
        let (service,safety,_,photos,api) = try await fixture()
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        try await service.automaticRun()
        let before = await api.trace().filter {$0 == "get:remote"}.count
        try await service.automaticRun()
        let after = await api.trace().filter {$0 == "get:remote"}.count
        XCTAssertEqual(after,before,"No changes, but still fetched confirmed historical trash")
    }
}
extension ForwardImmichAPITests {
    func testReviewUnauthorizedFailurePreservesHTTPCode() async throws {
        install(status:401)
        do { _ = try await client().asset(id); XCTFail() }
        catch {
            let detail = DeletionFailureDetail.capture(error,stage:"review")
            XCTAssertEqual(detail.errorDomain,"HTTPStatus")
            XCTAssertEqual(detail.errorCode,401)
            XCTAssertEqual(detail.attempts,1)
        }
    }
}

final class ReviewClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ date:Date) {value = date}
    func read() -> Date {lock.lock();defer {lock.unlock()};return value}
    func advance(_ seconds:TimeInterval) {lock.lock();defer {lock.unlock()};value = value.addingTimeInterval(seconds)}
}
extension DeletionSafetyTests {
    func testReviewHealthyAutomaticQueueCrossesFiveMinutes() async throws {
        let t = Date(); let clock = ReviewClock(t)
        let (engine,store,backend,plan) = try await setup(input(2,now:t),now:t)
        await backend.setHook {clock.advance(301)}
        do {try await engine.execute(planID:plan.id,backend:backend,automaticReplanning:true,clock:{clock.read()})}
        catch {XCTAssertEqual(error as? DeletionSafetyError,.automaticPlanSuperseded)}
        XCTAssertNil(store.state.pausedReason)
        XCTAssertNil(store.state.plan)
        XCTAssertEqual(store.state.operations.filter {$0.status == .trashed}.count,1,
          "Expired automatic plan must replan without latching a failure")
    }
}
