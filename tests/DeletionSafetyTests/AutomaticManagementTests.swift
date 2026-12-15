import XCTest
@testable import DeletionSafety

private actor ManagementContextProbe {
    private var count = 0
    func next() -> Int { count += 1; return count }
}

final class AutomaticManagementTests:XCTestCase {
    func legacyFixture() async throws -> (ForwardSyncService, DeletionSafetyController, MemorySafetyStore, FakePhotos, FakeForwardAPI) {
        let (_,_,store,photos,api) = try await ForwardSyncTests().fixture()
        // Simulate the existing database from the manual-adoption release.
        store.state.catalog!.mappings[0].managed = false
        let safety = try DeletionSafetyController(store:store)
        return (ForwardSyncService(safety:safety,photos:photos,api:api),safety,store,photos,api)
    }

    func testExistingDatabaseAutomaticallyJoinsManagementWithoutRehashingOrWrites() async throws {
        let (service,_,store,_,api) = try await legacyFixture()
        let matching = store.state.catalog!.matching!
        let token = store.state.catalog!.scope
        _ = try await service.synchronizeMatching(allowHashing:false)
        XCTAssertTrue(store.state.catalog!.mappings[0].managed)
        XCTAssertEqual(store.state.catalog!.scope,token)
        XCTAssertEqual(store.state.catalog!.matching!.fingerprints,matching.fingerprints)
        XCTAssertFalse(store.state.enabled)
        XCTAssertTrue(store.state.operations.isEmpty)
        let calls = await api.trace()
        XCTAssertFalse(calls.contains { $0.hasPrefix("trash:") || $0.hasPrefix("restore:") })
    }

    func testDeleteAndRestoreRunAutomaticallyWithoutManualAdoption() async throws {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        XCTAssertTrue(store.state.catalog!.mappings[0].managed)
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        try await service.automaticRun()
        XCTAssertEqual(store.state.operations.last?.status,.trashed)
        await photos.set(ids:["A","B","anchor"])
        try await service.automaticRun()
        XCTAssertEqual(store.state.operations.last?.status,.restored)
        let calls = await api.trace()
        XCTAssertEqual(calls.filter { $0.hasPrefix("trash:") },["trash:remote"])
        XCTAssertEqual(calls.filter { $0.hasPrefix("restore:") },["restore:remote"])
    }

    func testAutomaticDeletionUsesIncrementalInventoryAfterMatching() async throws {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        try await safety.setEnabled(true)
        await photos.resetInventoryTrace()
        await photos.set(ids:["B","anchor"],deleted:["A"])
        try await service.automaticRun()
        XCTAssertEqual(store.state.operations.last?.status,.trashed)
        let trace = await photos.inventoryTrace()
        XCTAssertGreaterThan(trace.matching,0)
        XCTAssertEqual(trace.full,0)
        let calls = await api.trace()
        XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")},["trash:remote"])
    }

    func testManualContinueImmediatelyDeletesAndRestoresWithoutAnotherScheduledRun() async throws {
        for matchingEnabled in [true,false] {
            let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
            try await safety.setMatchingEnabled(matchingEnabled)
            try await safety.setEnabled(true)
            await photos.resetInventoryTrace()
            await photos.set(ids:["B","anchor"],deleted:["A"])
            try await service.continueMatching(allowHashing:false)
            XCTAssertEqual(store.state.operations.last?.status,.trashed)
            await photos.set(ids:["A","B","anchor"])
            try await service.continueMatching()
            XCTAssertEqual(store.state.operations.last?.status,.restored)
            XCTAssertEqual(store.state.catalog?.matching?.enabled,matchingEnabled)
            let trace = await photos.inventoryTrace()
            XCTAssertEqual(trace.full,0)
            let calls = await api.trace()
            XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")},["trash:remote"])
            XCTAssertEqual(calls.filter {$0.hasPrefix("restore:")},["restore:remote"])
        }
    }

    func testManualContinueDoesNotEnableDeletionOrClearPause() async throws {
        for paused in [false,true] {
            let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
            if paused { try await safety.stop() }
            let reason = store.state.pausedReason
            await photos.set(ids:["B","anchor"],deleted:["A"])
            try await service.continueMatching()
            XCTAssertFalse(store.state.enabled)
            XCTAssertEqual(store.state.pausedReason,reason)
            XCTAssertTrue(store.state.catalog!.knownDeletedIDs.contains("A"))
            let calls = await api.trace()
            XCTAssertFalse(calls.contains {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")})
        }
    }

    func testManualContinuePreservesBulkWarningOnRepeatedClicks() async throws {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        try await safety.setDeletionSettings(ForwardDeletionSettings(maximumPercentInWindow:1))
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        try await service.continueMatching()
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertFalse(store.state.plan!.reasons.isEmpty)
        let reason = store.state.pausedReason
        try await service.continueMatching()
        XCTAssertEqual(store.state.pausedReason,reason)
        XCTAssertNil(store.state.approval)
        let calls = await api.trace()
        XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")})
    }

    func testManualContinueStopsOnUnsafeChecksWithoutWriting() async throws {
        for failure in ["permission","owner","network","trash","missingEvidence"] {
            let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
            try await safety.setEnabled(true)
            await photos.set(ids:["B","anchor"],deleted:failure == "missingEvidence" ? []:["A"])
            switch failure {
            case "permission": await photos.setFailure()
            case "owner": await api.setOwner("different-account")
            case "network": await api.setFailure()
            case "trash": await api.setTrashDays(6)
            default: break
            }
            do {try await service.continueMatching()} catch {}
            if failure == "missingEvidence" {
                XCTAssertFalse(store.state.catalog!.knownDeletedIDs.contains("A"))
                XCTAssertTrue(store.state.plan?.targets.isEmpty != false)
            } else { XCTAssertNotNil(store.state.pausedReason,failure) }
            let calls = await api.trace()
            XCTAssertFalse(calls.contains {$0.hasPrefix("trash:") || $0.hasPrefix("restore:")},failure)
        }
    }

    func testIncrementalPreflightFailureNeverFallsBackOrWrites() async throws {
        for failure in ["permission","history"] {
            let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
            try await safety.setEnabled(true)
            await photos.set(ids:["B","anchor"],deleted:["A"])
            let preview = try await service.preview(onlyRelevantRemotes:true)
            await photos.resetInventoryTrace()
            if failure == "permission" {await photos.setFailure()}
            else {await photos.invalidateIncrementalHistory()}
            do {try await service.apply(planID:preview.plan.id);XCTFail()} catch {}
            XCTAssertNotNil(store.state.pausedReason)
            let trace = await photos.inventoryTrace()
            XCTAssertEqual(trace.full,0)
            XCTAssertGreaterThan(trace.matching,0)
            let calls = await api.trace()
            XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")})
        }
    }

    func testIncrementalPreflightRejectsChangedSignatureEvenWhenIDsStayTheSame() async throws {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.preview(onlyRelevantRemotes:true)
        await photos.setSignature("modified-after-preview")
        do {try await service.apply(planID:preview.plan.id);XCTFail()} catch {}
        XCTAssertNotNil(store.state.pausedReason)
        let calls = await api.trace()
        XCTAssertFalse(calls.contains {$0.hasPrefix("trash:")})
    }

    func testSingleDeletionNeverFetchesUnrelatedPresentRemoteAssets() async throws {
        let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
        var catalog = store.state.catalog!
        // This unrelated remote cannot be fetched. It must not delay or fail the one-item plan.
        catalog.mappings.append(ForwardResourceMapping(sourceID:"B",role:"original",remoteID:"unrelated",checksum:"other",livePhotoVideoID:nil,managed:true))
        try await safety.saveCatalog(catalog)
        try await safety.setEnabled(true)
        await photos.set(ids:["B","anchor"],deleted:["A"])
        let preview = try await service.preview(onlyRelevantRemotes:true)
        XCTAssertEqual(preview.plan.targets.count,1)
        try await service.apply(planID:preview.plan.id)
        let calls = await api.trace()
        XCTAssertFalse(calls.contains("get:unrelated"))
        XCTAssertEqual(calls.filter {$0.hasPrefix("trash:")},["trash:remote"])
    }

    func testPreviouslyAssociatedDeletedSourceRequiresAffirmativeDeletionEvidence() async throws {
        for hasEvidence in [false,true] {
            let (service,_,store,photos,_) = try await legacyFixture()
            await photos.set(ids:["B","anchor"],deleted:hasEvidence ? ["A"]:[])
            _ = try await service.synchronizeMatching(allowHashing:false)
            let preview = try await service.preview(onlyRelevantRemotes:true)
            XCTAssertEqual(store.state.catalog!.mappings[0].managed,hasEvidence)
            XCTAssertEqual(preview.plan.targets.count,hasEvidence ? 1:0)
            XCTAssertFalse(store.state.enabled)
            XCTAssertTrue(store.state.operations.isEmpty)
        }
    }

    func testExplicitKeepSurvivesMatchingAndPreview() async throws {
        let (service,safety,store,_,_) = try await legacyFixture()
        var catalog = store.state.catalog!
        catalog.mappings[0].keptByUser = true
        try await safety.saveCatalog(catalog)
        _ = try await service.synchronizeMatching(allowHashing:false)
        _ = try await service.preview()
        XCTAssertFalse(store.state.catalog!.mappings[0].managed)
        XCTAssertTrue(store.state.catalog!.mappings[0].keptByUser)
    }

    func testFailedPermissionAccountOrNetworkCheckNeverPromotesLegacyMappings() async throws {
        for failure in ["permission","owner","network"] {
            let (service,_,store,photos,api) = try await legacyFixture()
            if failure == "permission" { await photos.setFailure() }
            else if failure == "owner" { await api.setOwner("other-account") }
            else { await api.setFailure() }
            do { _ = try await service.synchronizeMatching(allowHashing:false);XCTFail() } catch {}
            XCTAssertFalse(store.state.catalog!.mappings[0].managed)
            XCTAssertNotNil(store.state.pausedReason)
            XCTAssertTrue(store.state.operations.isEmpty)
        }
    }

    func testAutomaticallyManagedAssetStillCannotDeleteWrongRemote() async throws {
        for invalid in ["checksum","external"] {
            let (service,safety,store,photos,api) = try await ForwardSyncTests().fixture()
            try await safety.setEnabled(true)
            await photos.set(ids:["B","anchor"],deleted:["A"])
            if invalid == "checksum" { await api.set("remote",checksum:"wrong") }
            else { await api.set("remote",library:"external-library") }
            do { try await service.automaticRun();XCTFail() } catch {}
            XCTAssertNotNil(store.state.pausedReason)
            let calls = await api.trace()
            XCTAssertFalse(calls.contains { $0.hasPrefix("trash:") })
        }
    }

    func testAccountChangeDuringLookupCannotPromoteExistingOrNewMappings() async throws {
        let (service,_,store,_,api) = try await legacyFixture()
        let probe = ManagementContextProbe()
        await api.setContextHook {
            if await probe.next() == 2 { await api.setOwner("changed-during-check") }
        }
        do { _ = try await service.synchronizeMatching(allowHashing:false);XCTFail() } catch {}
        XCTAssertFalse(store.state.catalog!.mappings[0].managed)
        XCTAssertNotNil(store.state.pausedReason)
        XCTAssertTrue(store.state.operations.isEmpty)
    }

    func testAutomaticManagementPreservesStopLatchAndDeletionSwitch() async throws {
        let (service,safety,store,_,api) = try await legacyFixture()
        try await safety.stop()
        let reason = store.state.pausedReason
        _ = try await service.synchronizeMatching(allowHashing:false)
        XCTAssertTrue(store.state.catalog!.mappings[0].managed)
        XCTAssertFalse(store.state.enabled)
        XCTAssertEqual(store.state.pausedReason,reason)
        try await service.automaticRun()
        let calls = await api.trace()
        XCTAssertFalse(calls.contains { $0.hasPrefix("trash:") || $0.hasPrefix("restore:") })
    }

    func testConflictAndUnknownAbsentSourcesAreNotAutomaticallyAdopted() {
        let scope = DeletionScope(server:"test",ownerID:"owner",libraryID:"photos")
        var catalog = ForwardSyncCatalog(scope:scope,baselineCount:10,token:Data([1]),currentIDs:["A"],lastHealthyAt:Date())
        catalog.mappings = [
          ForwardResourceMapping(sourceID:"A",role:"original",remoteID:"conflict",checksum:"h",livePhotoVideoID:nil,managed:false),
          ForwardResourceMapping(sourceID:"missing",role:"original",remoteID:"unknown",checksum:"h2",livePhotoVideoID:nil,managed:false)]
        catalog.conflicts = ["conflict"]
        catalog.automaticallyManageVerifiedMatches()
        XCTAssertTrue(catalog.mappings.allSatisfy { !$0.managed })
    }
}
