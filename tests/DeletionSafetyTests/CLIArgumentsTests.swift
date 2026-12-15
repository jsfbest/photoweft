import XCTest
@testable import DeletionSafety

final class CLIArgumentsTests:XCTestCase {
    func testMissingHistoryArchiveRequiresReviewTokenAndConfirmation() throws {
        let token = String(repeating:"a",count:64)
        XCTAssertEqual(try ImmiBridgeCLIInvocation.parse(["missing","--limit","5000"]).request.command,.missingRemotes)
        for args in [["archive-missing"],["archive-missing","--confirm"],["archive-missing","--review-token",token],["status","--review-token",token]] {
            XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(args))
        }
        let parsed = try ImmiBridgeCLIInvocation.parse(["archive-missing","--review-token",token,"--confirm"])
        XCTAssertEqual(parsed.request.command,.archiveMissingRemotes)
        XCTAssertEqual(parsed.request.reviewToken,token)
    }
    func testStatusAndHelpAreReadOnly() throws {
        XCTAssertTrue(try ImmiBridgeCLIInvocation.parse([]).help)
        let command = try ImmiBridgeCLIInvocation.parse(["status","--json"])
        XCTAssertEqual(command.request.command,.status);XCTAssertTrue(command.json)
    }
    func testServiceLifecycleHasExplicitCommands() throws {
        for (word,command) in [("start",ImmiBridgeControlCommand.serviceStart),("pause",.servicePause),("stop",.serviceStop),("restart",.serviceRestart)] {
            XCTAssertEqual(try ImmiBridgeCLIInvocation.parse(["service",word]).request.command,command)
        }
    }
    func testEnablingRiskyFeatureNeedsConfirmation() throws {
        for feature in ["deletion","upload"] {
            XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse([feature,"on"]))
            XCTAssertEqual(try ImmiBridgeCLIInvocation.parse([feature,"on","--confirm"]).request.enabled,true)
            XCTAssertEqual(try ImmiBridgeCLIInvocation.parse([feature,"off"]).request.enabled,false)
        }
    }
    func testSettingsUseSameValidationAsGUI() throws {
        let command = try ImmiBridgeCLIInvocation.parse(["settings","set","--window-minutes","10","--percent","1"])
        XCTAssertEqual(command.request.windowMinutes,10);XCTAssertEqual(command.request.percent,1)
        for value in ["0","-1","nan","inf","101"] {
            XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["settings","set","--percent",value]))
        }
        let daily = try ImmiBridgeCLIInvocation.parse([
            "settings","set","--daily-guard","off","--daily-count","150",
            "--daily-percent","2.5","--daily-remote","300"
        ])
        XCTAssertEqual(daily.request.dailyGuardEnabled,false)
        XCTAssertEqual(daily.request.dailyCount,150)
        XCTAssertEqual(daily.request.dailyPercent,2.5)
        XCTAssertEqual(daily.request.dailyRemoteCount,300)
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["settings","set","--daily-guard","maybe"]))
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["settings","set","--daily-count","zero"]))
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["settings","set","--daily-percent","0"]))
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["status","--daily-count","100"]))
    }
    func testApplyRequiresExactReviewedIdentityAndConfirmation() throws {
        let id = UUID().uuidString;let fingerprint = String(repeating:"a",count:64)
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["apply","--confirm"]))
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["apply","--plan",id,"--fingerprint",fingerprint]))
        let parsed = try ImmiBridgeCLIInvocation.parse(["apply","--plan",id,"--fingerprint",fingerprint,"--confirm"])
        XCTAssertEqual(parsed.request.planID,UUID(uuidString:id));XCTAssertEqual(parsed.request.fingerprint,fingerprint)
    }
    func testCLIHasNoCredentialOrFormalUnlockOption() {
        for option in ["--api-key","--password","--server","--force","--unlock-production"] {
            XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["status",option,"secret"]))
        }
    }
    func testUnknownDuplicateAndMisplacedOptionsReject() {
        for args in [["unknown"],["settings","set"],["status","--full"],["status","--percent","1"],["status","--json","--json"],["status","--endpoint-file"]] {
            XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(args))
        }
    }
}
