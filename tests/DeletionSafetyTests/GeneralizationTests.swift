import XCTest
import Darwin
@testable import DeletionSafety

final class GeneralizationTests:XCTestCase {
    func testIdentityUsesChosenBundleAndPreservesLegacyStorage() throws {
        XCTAssertNotEqual(ImmiBridgeApplicationIdentity.defaultBundleIdentifier,ImmiBridgeApplicationIdentity.defaultIsolatedBundleIdentifier)
        XCTAssertNotEqual(ImmiBridgeApplicationIdentity.keychainService(bundleIdentifier:ImmiBridgeApplicationIdentity.defaultBundleIdentifier),ImmiBridgeApplicationIdentity.keychainService(bundleIdentifier:ImmiBridgeApplicationIdentity.defaultIsolatedBundleIdentifier))
        for id in ["org.example.photos","com.company.product-beta"] {
            XCTAssertEqual(ImmiBridgeApplicationIdentity.keychainService(bundleIdentifier:id),id)
            XCTAssertEqual(ImmiBridgeApplicationIdentity.dataDirectoryName(bundleIdentifier:id),id)
        }
        for legacy in ImmiBridgeApplicationIdentity.legacyBundleIdentifiers {
            XCTAssertEqual(ImmiBridgeApplicationIdentity.keychainService(bundleIdentifier:legacy),legacy)
            XCTAssertEqual(ImmiBridgeApplicationIdentity.dataDirectoryName(bundleIdentifier:legacy),legacy.hasPrefix("dev.jason.") ? "dev.jason.ImmiBridgeSafety":legacy)
        }
        let parsed = try ImmiBridgeCLIInvocation.parse(["status","--bundle-id","org.example.photos"])
        XCTAssertTrue(parsed.endpointFile!.path.contains("/Containers/org.example.photos/"))
        for id in ["", "no-dot", "../escape", "org.example/path", "org..example", "org.空"] {
            XCTAssertThrowsError(try ImmiBridgeApplicationIdentity.endpointFile(bundleIdentifier:id))
        }
        XCTAssertThrowsError(try ImmiBridgeCLIInvocation.parse(["status","--bundle-id","org.example.photos","--endpoint-file","/tmp/file"]))
    }

    func testDiscoverySkipsStaleEndpointAndRejectsAmbiguousRunningAppsWithoutSending() async throws {
        let root = URL(fileURLWithPath:"/tmp/ib-general-" + String(UUID().uuidString.prefix(8)),isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer {try? FileManager.default.removeItem(at:root)}
        let counter = ControlTestCounter()
        let one = root.appendingPathComponent("one.json"),two = root.appendingPathComponent("two.json")
        let s1 = ImmiBridgeLocalServer(socketURL:root.appendingPathComponent("one.sock"),endpointFile:one) {await counter.handle($0)}
        try s1.start();defer{s1.stop()}
        let stale = root.appendingPathComponent("stale.json")
        try JSONEncoder().encode(ImmiBridgeControlEndpoint(version:1,pid:-1,socketPath:root.appendingPathComponent("gone.sock").path,session:"stale")).write(to:stale)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:stale.path)
        XCTAssertEqual(try ImmiBridgeLocalClient.resolveEndpointFile([stale,one]),one)
        let s2 = ImmiBridgeLocalServer(socketURL:root.appendingPathComponent("two.sock"),endpointFile:two) {await counter.handle($0)}
        try s2.start();defer{s2.stop()}
        XCTAssertThrowsError(try ImmiBridgeLocalClient.resolveEndpointFile([one,two]))
        let requests = await counter.value();XCTAssertEqual(requests,0)
    }

    func fixture() -> ForwardSyncCatalog {
        let scope = DeletionScope(server:"test",ownerID:"owner",libraryID:"photos")
        var c = ForwardSyncCatalog(scope:scope,baselineCount:10,token:Data([1]),currentIDs:["B","anchor"],lastHealthyAt:Date())
        c.knownDeletedIDs = ["A"]
        c.mappings = [
          .init(sourceID:"A",role:"original",remoteID:"root",checksum:"still",livePhotoVideoID:"movie",managed:true),
          .init(sourceID:"A",role:"pairedVideo",remoteID:"movie",checksum:"motion",livePhotoVideoID:nil,managed:true)]
        var matching = ForwardMatchingState()
        for id in c.currentIDs {matching.observedSignatures[id] = "v1";matching.indexedSignatures[id] = "v1"}
        c.matching = matching;return c
    }

    func testSharedLiveVideoIsProtectedForExistingUnmanagedAndKeptSources() throws {
        for reason in ["existing","unmanaged","kept"] {
            var c = fixture()
            if reason == "existing" {
                c.mappings.append(.init(sourceID:"B",role:"pairedVideo",remoteID:"movie",checksum:"motion",livePhotoVideoID:nil,managed:true))
            } else {
                var other = ForwardResourceMapping(sourceID:"gone",role:"original",remoteID:"other-root",checksum:"other",livePhotoVideoID:"movie",managed:reason == "kept")
                other.keptByUser = reason == "kept";c.mappings.append(other)
            }
            let root = ForwardRemoteAsset(id:"root",ownerID:"owner",checksum:"still",libraryID:nil,isTrashed:false,livePhotoVideoID:"movie")
            let result = try c.plan(remotes:["root":root],operations:[],consideredRemoteIDs:["root"])
            XCTAssertTrue(result.trash.isEmpty,reason)
            XCTAssertTrue(c.conflicts.contains("root"),reason)
        }
    }

    func testMotionMustBelongToTheSameSourceAssociation() throws {
        var c = fixture();c.mappings.removeAll {$0.role == "pairedVideo"}
        c.mappings.append(.init(sourceID:"another-gone-source",role:"pairedVideo",remoteID:"movie",checksum:"motion",livePhotoVideoID:nil,managed:true))
        XCTAssertTrue(c.hasUnsafePairedVideoReferences(rootID:"root",linkedID:"movie"))
        let root = ForwardRemoteAsset(id:"root",ownerID:"owner",checksum:"still",libraryID:nil,isTrashed:false,livePhotoVideoID:"movie")
        XCTAssertTrue(try c.plan(remotes:["root":root],operations:[],consideredRemoteIDs:["root"]).trash.isEmpty)
    }

    func testValidUnsharedMotionStillAllowsRootAndNeverStandaloneVideo() throws {
        var c = fixture()
        let root = ForwardRemoteAsset(id:"root",ownerID:"owner",checksum:"still",libraryID:nil,isTrashed:false,livePhotoVideoID:"movie")
        let result = try c.plan(remotes:["root":root],operations:[],consideredRemoteIDs:["root"])
        XCTAssertEqual(result.trash.map(\.remoteID),["root"])
    }

    func testRestoringOwnLivePhotoIsNotBlockedByAnotherRetainedRoot() throws {
        var c = fixture();c.currentIDs = ["A","anchor"]
        var retained = ForwardResourceMapping(sourceID:"B",role:"edited",remoteID:"retained-root",checksum:"other",livePhotoVideoID:"movie",managed:false)
        retained.keptByUser = true;c.mappings.append(retained)
        let planID = UUID()
        let operation = DeletionOperation(planID:planID,scope:c.scope,target:.init(sourceIDs:["A"],remoteID:"root",checksum:"still"),requestedAt:Date(),status:.trashed)
        let root = ForwardRemoteAsset(id:"root",ownerID:"owner",checksum:"still",libraryID:nil,isTrashed:true,livePhotoVideoID:"movie")
        let actions = try c.plan(remotes:["root":root],operations:[operation],consideredRemoteIDs:["root"])
        XCTAssertEqual(actions.restore.map(\.remoteID),["root"])
    }

    func testDiagnosticsReportPartialScopeAndRejectInvalidLimits() async throws {
        let store = MemorySafetyStore();let safety = try DeletionSafetyController(store:store)
        let photos = FakePhotos();let api = FakeForwardAPI(photos:photos)
        let service = ForwardSyncService(safety:safety,photos:photos,api:api)
        try await service.enroll()
        var c = store.state.catalog!
        c.currentIDs = Set((0..<1003).map {"source-\($0)"})
        c.matching!.fingerprints = c.currentIDs.map {.init(sourceID:$0,role:"original",checksum:$0,originalFilename:"same.jpg")}
        try await safety.saveCatalog(c)
        let report = try await service.diagnoseUnassociated(limit:1000)
        XCTAssertEqual(report.items.count,1000);XCTAssertEqual(report.totalSources,1003)
        let calls = await api.trace();XCTAssertEqual(calls.filter {$0.hasPrefix("filename:")}.count,1)
        XCTAssertTrue(store.state.operations.isEmpty)
        do {_ = try await service.diagnoseUnassociated(limit:0);XCTFail()}catch{XCTAssertEqual(error as? DeletionSafetyError,.invalidLimits)}
        XCTAssertEqual(try ImmiBridgeCLIInvocation.parse(["diagnose"]).request.limit,1000)
        XCTAssertEqual(try ImmiBridgeCLIInvocation.parse(["diagnose","--limit","2000"]).request.limit,2000)
    }
}
