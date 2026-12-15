import XCTest
@testable import DeletionSafety

final class SettingsDraftTests:XCTestCase {
    func testCleanFormFollowsCLIChanges() throws {
        var draft = ForwardDeletionSettingsDraft()
        let updated = ForwardDeletionSettings(
            windowMinutes:15,
            maximumPercentInWindow:2,
            dailyGuardEnabled:false,
            maximumSourcesPerDay:150,
            maximumPercentPerDay:3,
            maximumRemoteResourcesPerDay:300
        )
        draft.receive(updated)
        XCTAssertEqual(try draft.validatedValue(),updated)
        XCTAssertFalse(draft.hasConflict)
        XCTAssertFalse(draft.dailyGuardEnabled)
        XCTAssertEqual(draft.dailyCountText,"150")
    }
    func testUnsavedFormIsNotOverwrittenByCLI() throws {
        var draft = ForwardDeletionSettingsDraft()
        draft.percentText = "3"
        draft.dailyCountText = "175"
        let updated = ForwardDeletionSettings(windowMinutes:15,maximumPercentInWindow:2)
        draft.receive(updated)
        XCTAssertTrue(draft.hasConflict);XCTAssertEqual(draft.percentText,"3")
        XCTAssertEqual(draft.dailyCountText,"175")
        draft.reload(updated)
        XCTAssertFalse(draft.hasConflict);XCTAssertEqual(try draft.validatedValue(),updated)
    }
    func testInvalidRawTextCannotSaveAnOldValidBindingValue() throws {
        var draft = ForwardDeletionSettingsDraft();draft.percentText = "not a number"
        XCTAssertThrowsError(try draft.validatedValue())
        draft.percentText = "2abc";XCTAssertThrowsError(try draft.validatedValue())
        draft.percentText = "not a number"
        draft.receive(ForwardDeletionSettings(windowMinutes:20,maximumPercentInWindow:4))
        XCTAssertTrue(draft.hasConflict);XCTAssertEqual(draft.percentText,"not a number")
        draft.percentText = "2"
        draft.dailyCountText = "not a number"
        XCTAssertThrowsError(try draft.validatedValue())
    }
    func testContinueEditingWhileSaveCompletesPreservesNewDraft() throws {
        var draft = ForwardDeletionSettingsDraft();draft.percentText = "3"
        let saved = ForwardDeletionSettings(windowMinutes:10,maximumPercentInWindow:2)
        draft.acceptSaved(saved);draft.receive(saved)
        XCTAssertFalse(draft.hasConflict);XCTAssertEqual(draft.percentText,"3")
        XCTAssertEqual(draft.baseline,saved)
    }
    func testStaleGUIFormCannotOverwriteNewCLIPolicy() async throws {
        let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        let old = ForwardDeletionSettings()
        let cli = ForwardDeletionSettings(windowMinutes:15,maximumPercentInWindow:2)
        try await engine.setDeletionSettings(cli)
        let revision = store.state.revision
        do {try await engine.setDeletionSettings(ForwardDeletionSettings(windowMinutes:30,maximumPercentInWindow:5),expected:old);XCTFail()}
        catch{XCTAssertEqual(error as? DeletionSafetyError,.staleSettings)}
        XCTAssertEqual(store.state.deletionSettings,cli);XCTAssertEqual(store.state.revision,revision)
    }
    func testSavingUnchangedSettingsDoesNotDiscardReviewedPlan() async throws {
        let t = Date();let store = MemorySafetyStore();let engine = try DeletionSafetyController(store:store)
        let input = DeletionSettingsTests().observation(now:t,count:1)
        let plan = try await engine.preview(input,now:t)
        let revision = store.state.revision
        try await engine.setDeletionSettings(ForwardDeletionSettings(),expected:ForwardDeletionSettings())
        XCTAssertEqual(store.state.plan?.id,plan.id);XCTAssertEqual(store.state.revision,revision)
    }

}
