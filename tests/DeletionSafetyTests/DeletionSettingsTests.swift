import XCTest
@testable import DeletionSafety

final class DeletionSettingsTests:XCTestCase {
    func observation(now:Date, count:Int = 3, baseline:Int = 1000) -> DeletionObservation {
        DeletionObservation(scope:DeletionScope(server:"https://test.invalid",ownerID:"test",libraryID:"test"),observedAt:now,
          baselineCount:baseline,currentCount:baseline,targets:(0..<count).map {DeletionTarget(sourceIDs:["s-\($0)"],remoteID:"r-\($0)",checksum:"h")},
          fullyAuthorized:true,libraryAvailable:true,scanComplete:true,hasDeletionEvidence:true,trashEnabled:true,trashDays:30,errors:[])
    }
    func testSavedPercentageReallyChangesWholeBatchDecision() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        let low = try ForwardDeletionSettings(maximumPercentInWindow:0.2).limits()
        let high = try ForwardDeletionSettings(maximumPercentInWindow:0.5).limits()
        let blocked = try await engine.preview(observation(now:t),limits:low,now:t)
        XCTAssertTrue(blocked.reasons.contains("短时间累计删除数量或比例超限"))
        try await engine.cancelPlan()
        let allowed = try await engine.preview(observation(now:t),limits:high,now:t)
        XCTAssertFalse(allowed.reasons.contains("短时间累计删除数量或比例超限"))
    }
    func testSmallLibraryFloorCannotSilentlyOverrideSelectedPercentage() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        let plan = try await engine.preview(observation(now:t,count:1,baseline:10),limits:ForwardDeletionSettings(maximumPercentInWindow:1).limits(),now:t)
        XCTAssertTrue(plan.reasons.contains("短时间累计删除数量或比例超限"))
    }
    func testBatchAndRemoteCountsDoNotOverrideConfiguredWindowPercent() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        let settings = ForwardDeletionSettings(windowMinutes:5,maximumPercentInWindow:2,dailyGuardEnabled:false)
        let allowed = try await engine.preview(observation(now:t,count:51,baseline:10000),limits:settings.limits(),now:t)
        XCTAssertTrue(allowed.reasons.isEmpty)
        try await engine.cancelPlan()
        let blocked = try await engine.preview(observation(now:t,count:201,baseline:10000),limits:settings.limits(),now:t)
        XCTAssertTrue(blocked.reasons.contains("短时间累计删除数量或比例超限"))
    }
    func testInvalidPercentageAndNonFiniteInputsRejected() {
        for percent in [0.0,-1,100.1,Double.nan,Double.infinity] {
            XCTAssertThrowsError(try ForwardDeletionSettings(maximumPercentInWindow:percent).validate())
        }
    }
    func testSavingSettingsInvalidatesPlanAndCannotClearPauseOrBudgets() async throws {
        let t = Date();let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        _ = try await engine.preview(observation(now:t,count:26),now:t)
        XCTAssertNotNil(store.state.pausedReason)
        try await engine.setDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow:5))
        XCTAssertNil(store.state.plan);XCTAssertNil(store.state.approval);XCTAssertNotNil(store.state.pausedReason)
    }
    func testMatchingAndDeletionSwitchesRemainIndependent() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        var catalog = ForwardSyncCatalog(scope:DeletionScope(server:"https://test.invalid",ownerID:"test",libraryID:"test"),baselineCount:10,token:Data([1]),currentIDs:["anchor"],lastHealthyAt:Date())
        catalog.matching = ForwardMatchingState()
        try await engine.saveCatalog(catalog)
        try await engine.setMatchingEnabled(false)
        XCTAssertFalse(store.state.catalog!.matching!.enabled);XCTAssertFalse(store.state.enabled)
        try await engine.setEnabled(true)
        XCTAssertFalse(store.state.catalog!.matching!.enabled);XCTAssertTrue(store.state.enabled)
        try await engine.setEnabled(false);try await engine.setMatchingEnabled(true)
        XCTAssertTrue(store.state.catalog!.matching!.enabled);XCTAssertFalse(store.state.enabled)
    }
    func testDefaultIsTenMinutesAndOnePercent() throws {
        let settings = ForwardDeletionSettings();let limits = try settings.limits()
        XCTAssertEqual(limits.windowSeconds,600)
        XCTAssertEqual(limits.perWindowFraction,0.01)
        XCTAssertTrue(settings.dailyGuardEnabled)
        XCTAssertEqual(limits.perDay,100)
        XCTAssertEqual(limits.perDayFraction,0.02)
        XCTAssertEqual(limits.remotePerDay,200)
    }
    func testDailyGuardCanBeConfiguredOrDisabledWithoutRemovingOtherLimits() throws {
        let custom = ForwardDeletionSettings(
            dailyGuardEnabled:true,
            maximumSourcesPerDay:140,
            maximumPercentPerDay:2.5,
            maximumRemoteResourcesPerDay:280
        )
        let customLimits = try custom.limits()
        XCTAssertEqual(customLimits.perDay,140)
        XCTAssertEqual(customLimits.perDayFraction,0.025)
        XCTAssertEqual(customLimits.remotePerDay,280)
        XCTAssertEqual(customLimits.perWindowFraction,0.01)

        let disabled = ForwardDeletionSettings(dailyGuardEnabled:false)
        let disabledLimits = try disabled.limits()
        XCTAssertEqual(disabledLimits.perDay,Int.max)
        XCTAssertEqual(disabledLimits.perDayFraction,1)
        XCTAssertEqual(disabledLimits.remotePerDay,Int.max)
        XCTAssertEqual(disabledLimits.perWindowFraction,0.01)
    }
    func testDisabledDailyGuardAllowsTheNextPlanWhileRollingWindowStillApplies() async throws {
        let t = Date()
        let store = MemorySafetyStore()
        store.state.operations = (0..<100).map { i in
            DeletionOperation(
                planID:UUID(),
                scope:observation(now:t).scope,
                target:DeletionTarget(sourceIDs:["old-\(i)"],remoteID:"remote-\(i)",checksum:"h"),
                requestedAt:t.addingTimeInterval(-3600),
                status:.trashed
            )
        }
        let engine = try DeletionSafetyController(store:store)
        let enabled = try await engine.preview(observation(now:t,count:1,baseline:10000),now:t)
        XCTAssertTrue(enabled.reasons.contains("24 小时累计删除数量或比例超限"))

        let disabledSettings = ForwardDeletionSettings(dailyGuardEnabled:false)
        let disabled = try await engine.preview(
            observation(now:t,count:1,baseline:10000),
            limits:disabledSettings.limits(),
            now:t
        )
        XCTAssertFalse(disabled.reasons.contains("24 小时累计删除数量或比例超限"))
        XCTAssertEqual(disabled.daySourceCount,101)
        XCTAssertEqual(disabled.limits.perWindowFraction,0.01)
    }
    func testDisabledDailyGuardHasNoImplicitBaselineSizedDayCap() async throws {
        let t = Date();let store = MemorySafetyStore()
        store.state.operations = (0..<11).map { i in
            DeletionOperation(planID:UUID(),scope:observation(now:t).scope,
              target:DeletionTarget(sourceIDs:["old-\(i)"],remoteID:"remote-\(i)",checksum:"h"),
              requestedAt:t.addingTimeInterval(-3600),status:.trashed)
        }
        let engine = try DeletionSafetyController(store:store)
        let settings = ForwardDeletionSettings(windowMinutes:5,maximumPercentInWindow:100,dailyGuardEnabled:false)
        let plan = try await engine.preview(observation(now:t,count:1,baseline:10),limits:settings.limits(),now:t)
        XCTAssertFalse(plan.reasons.contains("24 小时累计删除数量或比例超限"))
    }
    func testLegacySettingsDecodeKeepsTheExistingTwentyFourHourDefaults() throws {
        let legacy = Data(#"{"windowMinutes":5,"maximumPercentInWindow":2}"#.utf8)
        let settings = try JSONDecoder().decode(ForwardDeletionSettings.self,from:legacy)
        XCTAssertEqual(settings.windowMinutes,5)
        XCTAssertEqual(settings.maximumPercentInWindow,2)
        XCTAssertTrue(settings.dailyGuardEnabled)
        XCTAssertEqual(settings.maximumSourcesPerDay,100)
        XCTAssertEqual(settings.maximumPercentPerDay,2)
        XCTAssertEqual(settings.maximumRemoteResourcesPerDay,200)
    }
    func testPlanReportsRollingDaySourceCount() async throws {
        let t = Date()
        let store = MemorySafetyStore()
        store.state.operations = (0..<3).map { i in
            DeletionOperation(
                planID:UUID(),
                scope:observation(now:t).scope,
                target:DeletionTarget(sourceIDs:["day-\(i)"],remoteID:"remote-\(i)",checksum:"h"),
                requestedAt:t.addingTimeInterval(-3600),
                status:.trashed
            )
        }
        let engine = try DeletionSafetyController(store:store)
        let plan = try await engine.preview(observation(now:t,count:2),now:t)
        XCTAssertEqual(plan.daySourceCount,5)
    }
    func testChangingWindowChangesWhichSourceDeletionsCount() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        var observed = observation(now:t,count:0)
        observed.sourceDeletionEvents = (0..<3).map {ForwardSourceDeletionEvent(sourceID:"old-\($0)",observedAt:t.addingTimeInterval(-120))}
        let short = try await engine.preview(observed,limits:ForwardDeletionSettings(windowMinutes:1,maximumPercentInWindow:0.2).limits(),now:t)
        XCTAssertEqual(short.windowSourceCount,0)
        XCTAssertFalse(short.reasons.contains("短时间累计删除数量或比例超限"))
        let longer = try await engine.preview(observed,limits:ForwardDeletionSettings(windowMinutes:3,maximumPercentInWindow:0.2).limits(),now:t)
        XCTAssertEqual(longer.windowSourceCount,3)
        XCTAssertTrue(longer.reasons.contains("短时间累计删除数量或比例超限"))
    }
    func testExactPercentageIsAllowedAndOnlyExceedingTriggers() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        // 0.29% * 10,000 must be 29 despite binary floating point rounding.
        let limits = try ForwardDeletionSettings(windowMinutes:10,maximumPercentInWindow:0.29).limits()
        var observed = observation(now:t,count:0,baseline:10000)
        observed.sourceDeletionEvents = (0..<29).map {ForwardSourceDeletionEvent(sourceID:"s-\($0)",observedAt:t)}
        let exact = try await engine.preview(observed,limits:limits,now:t)
        XCTAssertEqual(exact.windowSourceCount,29)
        XCTAssertFalse(exact.reasons.contains("短时间累计删除数量或比例超限"))
        observed.sourceDeletionEvents!.append(ForwardSourceDeletionEvent(sourceID:"over",observedAt:t))
        let over = try await engine.preview(observed,limits:limits,now:t)
        XCTAssertTrue(over.reasons.contains("短时间累计删除数量或比例超限"))
    }
    func testRollingBoundaryCountsAtBoundaryThenExpires() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        let limits = try ForwardDeletionSettings(windowMinutes:1,maximumPercentInWindow:0.2).limits()
        var observed = observation(now:t,count:0)
        observed.sourceDeletionEvents = (0..<3).map {ForwardSourceDeletionEvent(sourceID:"s-\($0)",observedAt:t.addingTimeInterval(-60))}
        let boundary = try await engine.preview(observed,limits:limits,now:t)
        XCTAssertEqual(boundary.windowSourceCount,3)
        try await engine.cancelPlan()
        observed = observation(now:t.addingTimeInterval(1),count:0)
        observed.sourceDeletionEvents = (0..<3).map {ForwardSourceDeletionEvent(sourceID:"s-\($0)",observedAt:t.addingTimeInterval(-60))}
        let expired = try await engine.preview(observed,limits:limits,now:t.addingTimeInterval(1))
        XCTAssertEqual(expired.windowSourceCount,0)
        XCTAssertFalse(expired.reasons.contains("短时间累计删除数量或比例超限"))
    }
    func testChangingSettingsCannotResetPreviouslyExecutedBatchBudget() async throws {
        let t = Date();let store = MemorySafetyStore()
        store.state.operations = (0..<2).map {i in DeletionOperation(planID:UUID(),scope:observation(now:t).scope,
          target:DeletionTarget(sourceIDs:["old-\(i)"],remoteID:"old-\(i)",checksum:"h"),requestedAt:t.addingTimeInterval(-30),status:.trashed)}
        let engine = try DeletionSafetyController(store:store)
        let settings = ForwardDeletionSettings(windowMinutes:1,maximumPercentInWindow:0.2)
        try await engine.setDeletionSettings(settings)
        let plan = try await engine.preview(observation(now:t,count:1),limits:settings.limits(),now:t)
        XCTAssertEqual(plan.windowSourceCount,3)
        XCTAssertTrue(plan.reasons.contains("短时间累计删除数量或比例超限"))
        XCTAssertEqual(store.state.operations.count,2)
    }
    func testDuplicateSourceEventsAreNotCountedAsDifferentPhotos() async throws {
        let t = Date();let engine = try DeletionSafetyController(store:MemorySafetyStore())
        var observed = observation(now:t,count:0)
        observed.sourceDeletionEvents = Array(repeating:ForwardSourceDeletionEvent(sourceID:"same",observedAt:t),count:100)
        let plan = try await engine.preview(observed,limits:ForwardDeletionSettings(maximumPercentInWindow:0.2).limits(),now:t)
        XCTAssertEqual(plan.windowSourceCount,1)
    }
    func testInvalidTimeWindowRejected() {
        for minutes in [0.0,-1,1441,Double.nan,Double.infinity] {
            XCTAssertThrowsError(try ForwardDeletionSettings(windowMinutes:minutes).validate())
        }
    }

    func testMidnightDoesNotResetRollingWindow() async throws {
        let formatter = ISO8601DateFormatter()
        let beforeMidnight = formatter.date(from:"2026-12-05T15:58:00Z")! // 23:58 Asia/Shanghai
        let afterMidnight = formatter.date(from:"2026-12-05T16:02:00Z")!  // 00:02 next day
        let engine = try DeletionSafetyController(store:MemorySafetyStore())
        var observed = observation(now:afterMidnight,count:0)
        observed.sourceDeletionEvents = (0..<11).map {ForwardSourceDeletionEvent(sourceID:"s-\($0)",observedAt:beforeMidnight)}
        let plan = try await engine.preview(observed,limits:ForwardDeletionSettings().limits(),now:afterMidnight)
        XCTAssertEqual(plan.windowSourceCount,11)
        XCTAssertTrue(plan.reasons.contains("短时间累计删除数量或比例超限"))
    }

}
