import XCTest
@testable import DeletionSafety

final class LocalizationTests:XCTestCase {
    func testEnglishAndChineseDisplayResources() {
        XCTAssertEqual(UIStrings.display("关联进度",language:"en"),"Association progress")
        XCTAssertEqual(UIStrings.display("Overview",language:"zh-Hans"),"总览")
        XCTAssertEqual(UIStrings.display("已核对 17 / 20 个项目",language:"en"),"Checked 17 / 20 items")
        XCTAssertEqual(UIStrings.display("服务：运行中",language:"en"),"Service: Running")
        XCTAssertEqual(UIStrings.display("通知",language:"en"),"Notifications")
        XCTAssertEqual(UIStrings.display("Mac 上传开始",language:"en"),"Mac upload started")
        XCTAssertEqual(UIStrings.display("系统通知尚未启用",language:"en"),"System notifications are not enabled")
        XCTAssertEqual(UIStrings.display("客户相册2026.JPG",language:"en"),"客户相册2026.JPG")
    }

    func testLanguageDoesNotChangeSafetyReasonOrStoredState() async throws {
        let store = MemorySafetyStore();let controller = try DeletionSafetyController(store:store)
        try await controller.stop()
        let before = store.state.pausedReason;let revision = store.state.revision
        XCTAssertEqual(UIStrings.display(before!,language:"en"),"Deletion was stopped by the user.")
        XCTAssertEqual(UIStrings.display(before!,language:"zh-Hans"),before)
        XCTAssertEqual(store.state.pausedReason,before)
        XCTAssertEqual(store.state.revision,revision)
        XCTAssertFalse(store.state.enabled)
    }
}
