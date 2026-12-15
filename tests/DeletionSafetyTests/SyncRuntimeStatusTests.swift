import XCTest
@testable import DeletionSafety

final class SyncRuntimeStatusTests: XCTestCase {
    func status(storage: Bool = true, reason: String? = nil, running: Bool = false, paused: Bool = false,
                checking: Bool = false, errors: Int = 0, conflicts: Int = 0, scheduled: Bool = false, enabled: Bool = false) -> SyncRuntimeStatus {
        SyncRuntimeStatus(storageAvailable: storage, pauseReason: reason, uploadRunning: running,
          uploadPaused: paused, deletionRunning: checking, deletionActivity: "匹配已有照片", errorCount: errors,
          conflictCount: conflicts, uploadScheduled: scheduled, deletionEnabled: enabled)
    }
    func testStartedProcessDoesNotClaimSyncIsEnabledOrCompleted() {
        let result = status()
        XCTAssertEqual(result.phase,.disabled)
        XCTAssertTrue(result.title.contains("自动同步未启用"))
    }
    func testWaitingDoesNotClaimServerOrICloudAreHealthy() {
        for value in [status(scheduled:true),status(enabled:true)] {
            XCTAssertEqual(value.phase,.waiting)
            XCTAssertTrue(value.detail.contains("不代表"))
        }
    }
    func testDeletionPauseWinsEvenWhileUploadContinues() {
        let result = status(reason:"短时间大量删除",running:true,checking:true)
        XCTAssertEqual(result.phase,.protectionPaused)
        XCTAssertEqual(result.badge,"停删")
        XCTAssertTrue(result.detail.contains("上传任务仍在运行"))
        XCTAssertTrue(result.detail.contains("短时间大量删除"))
    }
    func testUnreadableSafetyStateIsNeverShownAsReady() {
        XCTAssertEqual(status(storage:false,scheduled:true,enabled:true).phase,.protectionPaused)
    }
    func testPausedUploadIsNotShownAsWorking() {
        XCTAssertEqual(status(running:true,paused:true).phase,.uploadPaused)
    }
    func testActivityIsVisibleDuringForwardWork() {
        let result = status(checking:true)
        XCTAssertEqual(result.phase,.checking)
        XCTAssertEqual(result.detail,"匹配已有照片")
    }
    func testErrorsAndConflictsCannotBecomeIdleSuccess() {
        XCTAssertEqual(status(errors:1,scheduled:true).phase,.attention)
        XCTAssertEqual(status(conflicts:1,enabled:true).phase,.attention)
    }
    func testUploadStateAndMenuBadgeAgree() {
        let result = status(running:true)
        XCTAssertEqual(result.phase,.uploading)
        XCTAssertEqual(result.badge,"上传中")
    }
    func testStopDoesNotClaimAnInflightJobAlreadyEnded() {
        let state = SyncRuntimeStatus(storageAvailable:true,pauseReason:nil,uploadRunning:false,uploadPaused:false,
          deletionRunning:true,deletionActivity:"request",errorCount:0,conflictCount:0,uploadScheduled:false,deletionEnabled:true,serviceMode:.stopped)
        XCTAssertEqual(state.phase,.serviceStopping);XCTAssertEqual(state.badge,"停止中")
    }
    func testUnconfirmedRequestCannotBeShownAsIdleSuccess() {
        let state = SyncRuntimeStatus(storageAvailable:true,pauseReason:nil,uploadRunning:false,uploadPaused:false,
          deletionRunning:false,deletionActivity:"",errorCount:0,conflictCount:0,uploadScheduled:false,deletionEnabled:true,uncertainCount:1)
        XCTAssertEqual(state.phase,.attention)
        XCTAssertTrue(state.title.contains("尚未确认"))
    }

    func testReadOnlyMatchingPauseIsNotCalledDeletionPause() {
        let value = SyncRuntimeStatus(storageAvailable:true,pauseReason:"需要重新核对",uploadRunning:false,uploadPaused:false,deletionRunning:false,deletionActivity:"",errorCount:0,conflictCount:0,uploadScheduled:false,deletionEnabled:false,matchingEnabled:true,matchingOnly:true)
        XCTAssertEqual(value.phase,.matchingPaused);XCTAssertTrue(value.title.contains("关联"));XCTAssertEqual(value.badge,"关联暂停")
    }
    func testInitialBuildAndDailyMonitoringHaveDifferentTitles() {
        let initial = SyncRuntimeStatus(storageAvailable:true,pauseReason:nil,uploadRunning:false,uploadPaused:false,deletionRunning:true,deletionActivity:"批次读取",errorCount:0,conflictCount:0,uploadScheduled:false,deletionEnabled:false,matchingEnabled:true,matchingOnly:true,initialIndexPending:true)
        XCTAssertEqual(initial.title,"正在关联照片")
        let daily = SyncRuntimeStatus(storageAvailable:true,pauseReason:nil,uploadRunning:false,uploadPaused:false,deletionRunning:true,deletionActivity:"增量读取",errorCount:0,conflictCount:0,uploadScheduled:false,deletionEnabled:false,matchingEnabled:true,matchingOnly:true)
        XCTAssertEqual(daily.title,"正在关联照片")
    }

    func testReadOnlyRecoveryShowsRecheckingWhileKeepingPauseProtection() {
        let value = SyncRuntimeStatus(storageAvailable:true,pauseReason:"原检查未通过",uploadRunning:false,uploadPaused:false,deletionRunning:true,deletionActivity:"重新核验关联条件（不执行删除）",errorCount:0,conflictCount:0,uploadScheduled:false,deletionEnabled:false,matchingEnabled:true,matchingOnly:true)
        XCTAssertEqual(value.phase,.checking);XCTAssertTrue(value.title.contains("重新核验"));XCTAssertTrue(value.detail.contains("仍保留"))
    }

}
