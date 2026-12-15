import XCTest
@testable import DeletionSafety

final class DeletionEventHistoryTests:XCTestCase {
    func catalog(_ now:Date) -> ForwardSyncCatalog {
        ForwardSyncCatalog(scope:DeletionScope(server:"test",ownerID:"owner",libraryID:"library"),baselineCount:1000,token:Data([1]),currentIDs:["anchor"],lastHealthyAt:now)
    }
    func testExpiredEventsNeverReappearAsFreshIncludingAfterRestart() throws {
        let now = Date();var c = catalog(now)
        c.knownDeletedIDs = Set((0..<30).map {"old-\($0)"})
        c.deletionEvents = c.knownDeletedIDs.map {ForwardSourceDeletionEvent(sourceID:$0,observedAt:now.addingTimeInterval(-86401))}
        for offset in [0.0,1.0,86402.0,172805.0] {
            try c.applyInventory(ids:["anchor"],deletedIDs:c.knownDeletedIDs,token:Data([1]),now:now.addingTimeInterval(offset))
            XCTAssertTrue(c.deletionEvents!.isEmpty)
            XCTAssertEqual(c.recentDeletedCount,0)
            XCTAssertEqual(c.knownDeletedIDs.count,30)
            c = try JSONDecoder().decode(ForwardSyncCatalog.self,from:JSONEncoder().encode(c))
        }
    }
    func testMissingLegacyTimestampsAreMigratedOnlyOnce() throws {
        let now = Date();var c = catalog(now)
        c.knownDeletedIDs = ["legacy"]
        try c.applyInventory(ids:["anchor"],deletedIDs:[],token:Data([1]),now:now)
        XCTAssertEqual(c.deletionEvents?.first?.observedAt,now)
        try c.applyInventory(ids:["anchor"],deletedIDs:[],token:Data([1]),now:now.addingTimeInterval(86401))
        XCTAssertTrue(c.deletionEvents!.isEmpty)
        XCTAssertEqual(c.deletionEventHistoryVersion,1)
    }
    func testRecentEvidenceKeepsOriginalTimeAndRealNewDeletionStillCounts() throws {
        let now = Date();var c = catalog(now)
        let original = now.addingTimeInterval(-100)
        c.knownDeletedIDs = ["old"];c.deletionEvents = [.init(sourceID:"old",observedAt:original)]
        try c.applyInventory(ids:["anchor"],deletedIDs:["old","new"],token:Data([1]),now:now)
        XCTAssertEqual(c.deletionEvents?.first {$0.sourceID == "old"}?.observedAt,original)
        XCTAssertEqual(c.deletionEvents?.first {$0.sourceID == "new"}?.observedAt,now)
        XCTAssertEqual(c.recentDeletedCount,2)
    }
    func testRestoreAndSecondDeletionProduceNewEvidenceWithoutResettingOldBudget() throws {
        let now = Date();var c = catalog(now)
        try c.applyInventory(ids:["anchor"],deletedIDs:["A"],token:Data([1]),now:now)
        try c.applyInventory(ids:["anchor","A"],deletedIDs:[],token:Data([1]),now:now.addingTimeInterval(1))
        try c.applyInventory(ids:["anchor"],deletedIDs:["A"],token:Data([1]),now:now.addingTimeInterval(2))
        XCTAssertEqual(c.deletionEvents?.count,2)
        XCTAssertEqual(c.deletionEvents?.last?.observedAt,now.addingTimeInterval(2))
        XCTAssertEqual(c.knownDeletedIDs,["A"])
    }
}
