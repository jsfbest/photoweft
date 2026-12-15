import Foundation
import AppKit
import AVFoundation
import CoreVideo
import CryptoKit

enum FixtureError: Error { case failed(String), sourceUnavailable }

// Synthetic inventory only: this executable never calls PhotoKit or reads real media.
actor FixturePhotos: ForwardPhotoSource {
    var ids: Set<String>
    var deleted: Set<String> = []
    var fail = false
    let hashes: [String:[ForwardResourceFingerprint]]
    init(_ hashes: [String:[ForwardResourceFingerprint]]) {
        self.hashes = hashes
        ids = Set(hashes.keys).union((0..<100).map { "anchor-\($0)" })
    }
    func remove(_ values: Set<String>) { ids.subtract(values); deleted.formUnion(values) }
    func returnSource(_ id: String) { ids.insert(id); deleted.remove(id) }
    func failReads() { fail = true }
    func inventory(since token: Data?) throws -> ForwardInventory {
        if fail { throw FixtureError.sourceUnavailable }
        return ForwardInventory(ids:ids,deletedIDs:deleted,token:Data([1]),signatures:Dictionary(uniqueKeysWithValues:ids.map {($0,"v1")}))
    }
    func fingerprints(for sourceIDs: Set<String>) -> [ForwardResourceFingerprint] {
        sourceIDs.sorted().flatMap { id in hashes[id] ?? [ForwardResourceFingerprint(sourceID:id,role:"original",checksum:String(repeating:"a",count:40))] }
    }
}

struct Fixture {
    let photos: FixturePhotos
    let safety: DeletionSafetyController
    let service: ForwardSyncService
    let api: ForwardImmichAPI
    let file: URL
}

@main struct RealDeletionAcceptance {
    static var checks = 0
    static func check(_ name: String, _ passed: Bool) throws {
        checks += 1
        print("  [\(passed ? "PASS":"FAIL")] real deletion: \(name)")
        if !passed { throw FixtureError.failed(name) }
    }
    static func jpeg(_ path: URL) throws {
        let image = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:16,pixelsHigh:16,bitsPerSample:8,samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        for i in 0..<(image.bytesPerRow * image.pixelsHigh) { image.bitmapData![i] = UInt8.random(in:0...255) }
        try image.representation(using:.jpeg,properties:[:])!.write(to:path)
    }
    static func video(_ path: URL) async throws {
        let writer = try AVAssetWriter(outputURL:path,fileType:.mov)
        let input = AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:32,AVVideoHeightKey:32])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32ARGB,kCVPixelBufferWidthKey as String:32,kCVPixelBufferHeightKey as String:32])
        writer.add(input)
        guard writer.startWriting() else { throw FixtureError.failed("video writer start") }
        writer.startSession(atSourceTime:.zero)
        for frame in 0..<10 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds:1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil,32,32,kCVPixelFormatType_32ARGB,nil,&buffer)
            guard let buffer else { throw FixtureError.failed("pixel buffer") }
            CVPixelBufferLockBaseAddress(buffer,[])
            memset(CVPixelBufferGetBaseAddress(buffer),Int32(frame*20),CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer,[])
            guard adaptor.append(buffer,withPresentationTime:CMTime(value:Int64(frame),timescale:10)) else { throw FixtureError.failed("video append") }
        }
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw FixtureError.failed("video finish") }
    }
    static func main() async {
        do { try await run() }
        catch { print("[FAIL] real deletion acceptance: \(error)");exit(1) }
    }
    static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 6, let base = URL(string:args[1]), TestEnvironmentBoundary.permits(base) else { throw FixtureError.failed("isolated endpoint required") }
        let key = args[2], root = URL(fileURLWithPath:args[3],isDirectory:true)
        let control = URL(fileURLWithPath:args[4]), wire = URL(fileURLWithPath:args[5])
        guard FileManager.default.fileExists(atPath:root.appendingPathComponent("disposable-fixture").path) else { throw FixtureError.failed("missing disposable fixture marker") }
        let client = ImmichClient(serverURL:base,apiKey:key,allowUploads:true)
        let api = try ForwardImmichAPI(serverURL:base,apiKey:key)
        let missingID = UUID().uuidString
        var missingClassified = false
        do {_ = try await api.asset(missingID)} catch {missingClassified = (error as? ForwardImmichError)?.assetID == missingID}
        try check("real unavailable asset GET preserves missing-or-permission ambiguity without writes",missingClassified)
        var allowedIDs: Set<String> = []
        func mode(_ mode: String) throws {
            try JSONSerialization.data(withJSONObject:["mode":mode,"allowedIDs":Array(allowedIDs)]).write(to:control,options:.atomic)
        }
        func writes() throws -> [[String:Any]] {
            guard let data = try? Data(contentsOf:wire), let text = String(data:data,encoding:.utf8) else { return [] }
            return try text.split(separator:"\n").map { try JSONSerialization.jsonObject(with:Data($0.utf8)) as! [String:Any] }.filter { ($0["method"] as? String == "DELETE" && $0["path"] as? String == "/api/assets") || $0["path"] as? String == "/api/trash/restore/assets" }
        }
        func upload(_ name: String, live: String? = nil, movie: Bool = false) async throws -> (String,String) {
            let path = root.appendingPathComponent(UUID().uuidString + (movie ? ".mov":".jpg"))
            if movie { try await video(path) } else { try jpeg(path) }
            let hash = try sha1HexFile(path)
            let uploaded = try await client.uploadAsset(fileURL:path,sha1Hex:hash,deviceId:"disposable-deletion-fixture",deviceAssetId:UUID().uuidString,filename:name + (movie ? ".mov":".jpg"),fileCreatedAt:Date(),fileModifiedAt:Date(),durationSeconds:movie ? 1:nil,isFavorite:false,livePhotoVideoId:live,metadata:[])
            allowedIDs.insert(uploaded.id);try mode("normal")
            return (uploaded.id,hash)
        }
        func fixture(_ label: String, _ resources: [String:[ForwardResourceFingerprint]]) async throws -> Fixture {
            let file = root.appendingPathComponent(label + ".json")
            let engine = try DeletionSafetyController(store:DeletionSafetyFileStore(url:file))
            let photos = FixturePhotos(resources)
            let service = ForwardSyncService(safety:engine,photos:photos,api:api)
            try await service.enroll();try await service.matchExisting()
            return Fixture(photos:photos,safety:engine,service:service,api:api,file:file)
        }
        func refs(_ source:String,_ asset:(String,String),role:String = "original") -> [ForwardResourceFingerprint] {
            [ForwardResourceFingerprint(sourceID:source,role:role,checksum:asset.1)]
        }
        func arm(_ fixture:Fixture) async throws {
            try await fixture.service.adoptMatches();try await fixture.safety.setEnabled(true)
        }
        func apply(_ fixture:Fixture,_ preview:ForwardSyncPreview) async throws {
            if !preview.plan.reasons.isEmpty { try await fixture.safety.approve(planID:preview.plan.id,fingerprint:preview.plan.fingerprint) }
            try await fixture.service.apply(planID:preview.plan.id)
        }
        // Read-only matching and the complete production service path use a real server.
        let a = try await upload("normal")
        let f = try await fixture("normal",["A":refs("A",a)])
        let initial = await f.safety.snapshot()
        try check("first verified match is automatically managed without enabling deletion",initial.catalog?.mappings.first?.remoteID == a.0 && initial.catalog?.mappings.first?.managed == true && !initial.enabled)
        try await arm(f);await f.photos.remove(["A"])
        let before = try writes().count
        let p = try await f.service.preview()
        let dryRemote = try await api.asset(a.0)
        try check("Dry Run has no remote writes and asset stays active",try writes().count == before && !dryRemote.isTrashed)
        try await apply(f,p)
        let trashedRemote = try await api.asset(a.0), trashedState = await f.safety.snapshot()
        try check("real DELETE enters trash and journal confirms",trashedRemote.isTrashed && trashedState.operations.last?.status == .trashed)
        let diagnosticCandidates = try await api.filenameCandidates("normal.jpg")
        try check("read-only filename diagnostics find the exact asset in trash",diagnosticCandidates.contains {$0.id == a.0 && $0.checksum == a.1 && $0.isTrashed})
        await f.photos.returnSource("A")
        let rp = try await f.service.preview()
        try check("returning source produces a restore of exactly the original ID",rp.restores.map(\.remoteID) == [a.0])
        try await apply(f,rp)
        let returnedRemote = try await api.asset(a.0)
        try check("real restore preserves ID and checksum",!returnedRemote.isTrashed && returnedRemote.checksum == a.1)

        let shared = try await upload("shared")
        let sf = try await fixture("shared",["A":refs("A",shared),"B":refs("B",shared)])
        try await arm(sf);await sf.photos.remove(["A"])
        let sp = try await sf.service.preview()
        let sharedRemote = try await api.asset(shared.0)
        try check("shared-checksum asset remains active while one source lives",sp.plan.targets.isEmpty && !sharedRemote.isTrashed)

        // A manual Immich restore while source stays absent must become a conflict, not a re-delete.
        let manual = try await upload("manual-restore")
        let mf = try await fixture("manual",["A":refs("A",manual)])
        try await arm(mf);await mf.photos.remove(["A"])
        try await apply(mf,mf.service.preview())
        try await api.restore(manual.0)
        let mp = try await mf.service.preview()
        try check("manual remote restore blocks repeated automatic deletion",mp.plan.targets.isEmpty && mp.catalog.conflicts == [manual.0])
        try await api.trash(shared.0)
        let manualTrash = try await sf.service.preview()
        try check("user's manual remote trash is never automatically restored",manualTrash.restores.isEmpty)

        // Failure before forwarding: the server still contains both assets; no next DELETE is sent.
        for fault in ["fail-before","response-lost","timeout-after"] {
            let x = try await upload(fault + "-one"), y = try await upload(fault + "-two")
            let ff = try await fixture(fault,["A":refs("A",x),"B":refs("B",y)])
            try await arm(ff);await ff.photos.remove(["A","B"])
            let fp = try await ff.service.preview()
            if !fp.plan.reasons.isEmpty { try await ff.safety.approve(planID:fp.plan.id,fingerprint:fp.plan.fingerprint) }
            let startWrites = try writes().count
            try mode(fault)
            var rejected = false, timedOut = false
            do { try await ff.service.apply(planID:fp.plan.id) } catch { rejected = true; timedOut = (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorTimedOut }
            if fault == "timeout-after" { try check("shipping URLSession reaches an actual request timeout",timedOut) }
            try mode("normal")
            let failed = await ff.safety.snapshot()
            try check("\(fault): first error stops whole batch with one unconfirmed write",rejected && failed.pausedReason != nil && failed.operations.last?.status == .requested && (try writes().count) == startWrites + 1)
            let trashed = try await [api.asset(x.0),api.asset(y.0)].filter(\.isTrashed).count
            try check("\(fault): observed real server outcome matches injected fault",trashed == (fault == "fail-before" ? 0:1))
            let restarted = try DeletionSafetyController(store:DeletionSafetyFileStore(url:ff.file))
            let restartedState = await restarted.snapshot()
            try check("\(fault): restart retains journal and pause and disarms deletion",!restartedState.enabled && restartedState.pausedReason != nil && restartedState.operations.last?.status == .requested)
            let catalog = failed.catalog!
            let backend = ForwardDeletionBackend(photos:ff.photos,api:api,catalog:catalog,targets:fp.plan.targets)
            var reconcileRejected = false
            do { try await restarted.reconcile(backend:backend) } catch { reconcileRejected = true }
            let reconciled = await restarted.snapshot()
            try check("\(fault): reconciliation never resends DELETE or clears pause",(try writes().count) == startWrites + 1 && reconciled.pausedReason != nil && (fault != "fail-before" ? reconciled.operations.last?.status == .trashed:reconcileRejected && reconciled.operations.last?.status == .requested))
        }
        // Actual server rejection (bad key) and a synthetic Photos permission failure before any write.
        let rejectAsset = try await upload("permission")
        for sourceFailure in [true,false] {
            let pf = try await fixture(sourceFailure ? "photo-denied":"api-denied",["A":refs("A",rejectAsset)])
            try await arm(pf);await pf.photos.remove(["A"])
            let pp = try await pf.service.preview();let count = try writes().count
            if sourceFailure { await pf.photos.failReads() }
            let rejectedService = sourceFailure ? pf.service:ForwardSyncService(safety:pf.safety,photos:pf.photos,api:try ForwardImmichAPI(serverURL:base,apiKey:"invalid-disposable-key"))
            var stopped = false
            do {try await rejectedService.apply(planID:pp.plan.id)}catch{stopped = true}
            let permissionState = await pf.safety.snapshot()
            try check("\(sourceFailure ? "source permission failure":"real API identity failure") causes zero deletes",stopped && permissionState.pausedReason != nil && (try writes().count) == count)
        }

        // A source recovered after preview invalidates that exact plan before any write.
        let stale = try await fixture("stale-source",["A":refs("A",rejectAsset)])
        try await arm(stale);await stale.photos.remove(["A"])
        let stalePlan = try await stale.service.preview();let staleWrites = try writes().count
        await stale.photos.returnSource("A")
        var staleRejected = false
        do {try await stale.service.apply(planID:stalePlan.plan.id)}catch{staleRejected = true}
        try check("source return between preview and apply prevents real deletion",staleRejected && (try writes().count) == staleWrites)

        // Rolling mass-deletion protection freezes the whole candidate set on a real backend.
        let massAsset = try await upload("mass-warning")
        let massResources = Dictionary(uniqueKeysWithValues:(0..<26).map { id in ("mass-\(id)",refs("mass-\(id)",massAsset)) })
        let mass = try await fixture("mass",massResources)
        try await arm(mass);await mass.photos.remove(Set(massResources.keys))
        let massWrites = try writes().count
        try await mass.service.automaticRun()
        let massState = await mass.safety.snapshot()
        try check("mass deletion freezes complete plan before any actual DELETE",massState.pausedReason != nil && massState.plan?.sourceCount == 26 && massState.plan?.reasons.contains("短时间累计删除数量或比例超限") == true && (try writes().count) == massWrites)
        try await mass.safety.setEnabled(false);try await mass.safety.setEnabled(true)
        try await mass.safety.setServiceMode(.stopped);try await mass.safety.setServiceMode(.running)
        try await mass.service.automaticRun()
        let restartedMass = await mass.safety.snapshot()
        try check("switch and service restart cannot bypass mass-deletion pause",(try writes().count) == massWrites && restartedMass.pausedReason != nil)

        // A lost restore response is journalled, reconciled read-only, and never repeated.
        let restoreAsset = try await upload("restore-response-lost")
        let restoreFixture = try await fixture("restore-response-lost",["A":refs("A",restoreAsset)])
        try await arm(restoreFixture);await restoreFixture.photos.remove(["A"])
        try await apply(restoreFixture,restoreFixture.service.preview())
        await restoreFixture.photos.returnSource("A")
        let restorePreview = try await restoreFixture.service.preview()
        let restoreWrites = try writes().count;try mode("response-lost")
        var restoreFailed = false
        do {try await restoreFixture.service.apply(planID:restorePreview.plan.id)}catch{restoreFailed = true}
        try mode("normal")
        let restoreState = await restoreFixture.safety.snapshot()
        let actualRestore = try await api.asset(restoreAsset.0)
        try check("lost restore response pauses with durable restoreRequested intent",restoreFailed && restoreState.pausedReason != nil && restoreState.operations.last?.status == .restoreRequested && !actualRestore.isTrashed)
        let restoreBackend = ForwardDeletionBackend(photos:restoreFixture.photos,api:api,catalog:restoreState.catalog!,targets:restorePreview.plan.targets)
        try await restoreFixture.safety.reconcile(backend:restoreBackend)
        let reconciledRestore = await restoreFixture.safety.snapshot()
        try check("restore reconciliation confirms without resending restore or clearing pause",(try writes().count) == restoreWrites + 1 && reconciledRestore.operations.last?.status == .restored && reconciledRestore.pausedReason != nil)

        // A true MOV + still pair is uploaded with the real uploader; no Photos library involved.
        let motion = try await upload("live-motion",movie:true)
        let still = try await upload("live-still",live:motion.0)
        try check("real Immich links synthetic Live Photo still to uploaded MOV",try await api.asset(still.0).livePhotoVideoID == motion.0)
        let lf = try await fixture("live",["L":refs("L",still) + refs("L",motion,role:"pairedVideo")])
        try await arm(lf);await lf.photos.remove(["L"])
        let lp = try await lf.service.preview();let lc = try writes().count
        try check("Live Photo deletion targets root only",lp.plan.targets.map(\.remoteID) == [still.0])
        try await apply(lf,lp)
        let afterLive = try writes().dropFirst(lc)
        try check("no independent paired-video DELETE was issued",afterLive.count == 1 && afterLive.first?["ids"] as? [String] == [still.0])
        try check("Live Photo root is in real trash",try await api.asset(still.0).isTrashed)
        await lf.photos.returnSource("L");let lr = try await lf.service.preview()
        try await apply(lf,lr)
        let restoredStill = try await api.asset(still.0), restoredMotion = try await api.asset(motion.0)
        try check("Live Photo restore preserves both resources and linkage",!restoredStill.isTrashed && !restoredMotion.isTrashed && restoredStill.livePhotoVideoID == motion.0)
        // The fixture admin key is scoped to this disposable server. Verify real owner
        // changes and unsafe trash configuration against the shipping adapter.
        func json(_ method:String,_ path:String,_ body:[String:Any]? = nil,bearer:String? = nil) async throws -> [String:Any] {
            var request = URLRequest(url:base.appendingPathComponent("api").appendingPathComponent(path))
            request.httpMethod = method;request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            if let bearer {request.setValue("Bearer " + bearer,forHTTPHeaderField:"Authorization")}
            else {request.setValue(key,forHTTPHeaderField:"x-api-key")}
            if let body {request.httpBody = try JSONSerialization.data(withJSONObject:body)}
            let (data,response) = try await URLSession.shared.data(for:request)
            guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else { throw FixtureError.failed("fixture setup API rejected: " + path + " HTTP " + String((response as? HTTPURLResponse)?.statusCode ?? 0)) }
            return data.isEmpty ? [:]:try JSONSerialization.jsonObject(with:data) as! [String:Any]
        }
        let adminLogin = try await json("POST","auth/login",["email":"admin@immibridge.test","password":"test1234"])
        guard let adminToken = adminLogin["accessToken"] as? String else {throw FixtureError.failed("fixture admin token missing")}
        let email = "other-" + UUID().uuidString + "@immibridge.test"
        _ = try await json("POST","admin/users",["email":email,"name":"Disposable second owner","password":"fixture-test-1234"],bearer:adminToken)
        let login = try await json("POST","auth/login",["email":email,"password":"fixture-test-1234"])
        guard let token = login["accessToken"] as? String else {throw FixtureError.failed("fixture login token missing")}
        let keyBody: [String:Any] = ["name":"disposable-owner-test","permissions":["all"]]
        let secondKeyDTO = try await json("POST","api-keys",keyBody,bearer:token)
        guard let secondKey = secondKeyDTO["secret"] as? String else {throw FixtureError.failed("second fixture key missing")}
        let secondAPI = try ForwardImmichAPI(serverURL:base,apiKey:secondKey)
        let ownerFixture = try await fixture("owner-switch",["A":refs("A",rejectAsset)])
        try await arm(ownerFixture);await ownerFixture.photos.remove(["A"])
        let ownerWrites = try writes().count
        let switched = ForwardSyncService(safety:ownerFixture.safety,photos:ownerFixture.photos,api:secondAPI)
        var ownerRejected = false
        do {_ = try await switched.preview()}catch{ownerRejected = error as? DeletionSafetyError == .scopeChanged}
        let ownerState = await ownerFixture.safety.snapshot()
        try check("real account switch rejects existing mappings and sends no deletes",ownerRejected && ownerState.pausedReason != nil && (try writes().count) == ownerWrites)

        let originalConfig = try await json("GET","system-config",bearer:adminToken)
        guard let originalTrash = originalConfig["trash"] as? [String:Any] else {throw FixtureError.failed("trash configuration missing")}
        for disabled in [true,false] {
            var config = originalConfig, trash = originalTrash
            trash["enabled"] = !disabled;trash["days"] = disabled ? 30:3;config["trash"] = trash
            _ = try await json("PUT","system-config",config,bearer:adminToken)
            var unsafeRejected = false
            do {_ = try await api.context()}catch{unsafeRejected = true}
            try check(disabled ? "real disabled trash is rejected":"real retention under seven days is rejected",unsafeRejected)
        }
        _ = try await json("PUT","system-config",originalConfig,bearer:adminToken)
        _ = try await api.context()
        let all = try writes()
        try check("every real DELETE is single-ID soft delete within fixture allowlist",all.filter{$0["method"] as? String == "DELETE"}.allSatisfy { ($0["force"] as? Bool) == false && ($0["ids"] as? [String])?.count == 1 && Set($0["ids"] as! [String]).isSubset(of:allowedIDs) })
        print("Real deletion checks: \(checks); failures: 0. Synthetic sources and disposable loopback Immich only.")
    }
}
