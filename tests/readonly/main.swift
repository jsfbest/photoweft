import Foundation
import Darwin

final class ReadOnlyProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var requests: [String] = []
    override class func canInit(with request: URLRequest) -> Bool {true}
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {request}
    override func startLoading() {
        Self.lock.lock();Self.requests.append((request.httpMethod ?? "GET") + " " + request.url!.path);Self.lock.unlock()
        let body: String
        switch request.url!.lastPathComponent {
        case "login": body = "{\"accessToken\":\"synthetic-session\"}"
        case "ping": body = "{\"res\":\"pong\"}"
        case "version": body = "{\"major\":3,\"minor\":1,\"patch\":0}"
        case "me": body = "{\"id\":\"owner\"}"
        case "features": body = "{\"trash\":true}"
        case "config": body = "{\"trashDays\":30}"
        case "bulk-upload-check":
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open();defer{stream.close()};var bytes = [UInt8](repeating:0,count:4096)
                while stream.hasBytesAvailable {let count = stream.read(&bytes,maxLength:bytes.count);if count <= 0 {break};data.append(bytes,count:count)}
            }
            let requestBody = try! JSONSerialization.jsonObject(with:data) as! [String:Any]
            let id = (requestBody["assets"] as! [[String:Any]])[0]["id"] as! String
            body = "{\"results\":[{\"id\":\"\(id)\",\"action\":\"accept\"}]}"
        default: body = "{}"
        }
        client!.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:nil)!,cacheStoragePolicy:.notAllowed)
        client!.urlProtocol(self,didLoad:Data(body.utf8));client!.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    static func trace() -> [String] {lock.lock();defer{lock.unlock()};return requests}
}
actor ReadOnlyRecoveryPhotos:ForwardPhotoSource {
    var failure = false
    func setFailure(_ value:Bool) {failure = value}
    func inventory(since token:Data?) throws -> ForwardInventory {
        if failure {throw DeletionSafetyError.unsafeObservation}
        return ForwardInventory(ids:["A"],deletedIDs:[],token:Data([1]),signatures:["A":"v1"])
    }
    func fingerprints(for ids:Set<String>) -> [ForwardResourceFingerprint] {
        ids.map {ForwardResourceFingerprint(sourceID:$0,role:"original",checksum:String(repeating:"a",count:40))}
    }
}
actor NoWriteBackend: DeletionSafetyBackend {
    var calls = 0
    func observe() throws -> DeletionObservation {calls += 1;throw DeletionSafetyError.disabled}
    func confirmSourcesDeleted(_ target:DeletionTarget) -> Bool {calls += 1;return true}
    func remoteState(_ id:String) throws -> DeletionRemoteState {calls += 1;throw DeletionSafetyError.disabled}
    func trash(_ id:String) {calls += 1}
    func count() -> Int {calls}
}
@main struct ReadOnlyAcceptance {
    static var checks = 0
    static func check(_ name:String,_ value:Bool) throws {
        checks += 1;print("[\(value ? "PASS":"FAIL")] readonly: \(name)")
        if !value {throw DeletionSafetyError.productionReadOnly}
    }
    static func rejected(_ name:String,_ operation:() async throws -> Void) async throws {
        var denied = false
        do{try await operation()}catch{denied = error as? DeletionSafetyError == .productionReadOnly}
        try check(name,denied)
    }
    static func main() async {
        setbuf(stdout,nil)
        do {try await run()} catch {print("[FAIL] readonly: \(error)");exit(1)}
    }
    static func run() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--auth-fixture" {
            let url = URL(string:CommandLine.arguments[2])!
            guard TestEnvironmentBoundary.permits(url) else {throw DeletionSafetyError.testEnvironmentOnly}
            let credential = try await ImmichAuthentication.signIn(server:url,email:"admin@immibridge.test",password:"test1234")
            try check("real password login returns a verified session",ImmichAuthentication.isSession(credential))
            let api = try ForwardImmichAPI(serverURL:url,apiKey:credential)
            let context = try await api.context()
            try check("real forward matcher authenticates using session bearer",!context.ownerID.isEmpty)
            let client = ImmichClient(serverURL:url,apiKey:credential)
            try await client.ping();try await client.getMe()
            try check("legacy connection client accepts same session",true)
            try await rejected("real session cannot enable asset writes") {try await api.trash(UUID().uuidString)}
            print("Real authentication checks: 4; failures: 0. Disposable local account only.")
            return
        }
        try check("read-only build flag is active",TestEnvironmentBoundary.productionReadOnly)
        try check("formal HTTPS and private LAN endpoints permitted for reads",TestEnvironmentBoundary.permitsConnection(URL(string:"https://photos.example.com")!) && TestEnvironmentBoundary.permitsConnection(URL(string:"http://192.168.1.10:2283")!))
        try check("write environment whitelist stays isolated",!TestEnvironmentBoundary.permits(URL(string:"https://photos.example.com")!))
        try check("URL credentials, queries and cleartext public hosts rejected",!["https://user:password@photos.example.com","https://photos.example.com?key=x","http://203.0.113.1:2283","http://192.168.fake.1.1","http://010.0.0.1","http://192..168.1.1"].contains {TestEnvironmentBoundary.permitsConnection(URL(string:$0)!)})
        try check("normal user photo reads are permitted",TestEnvironmentBoundary.photosReadsAllowed("jason"))
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [ReadOnlyProtocol.self]
        let base = URL(string:"https://readonly.invalid")!, session = URLSession(configuration:config)
        let api = try ForwardImmichAPI(serverURL:base,apiKey:"synthetic",configuration:config)
        let context = try await api.context()
        try check("real adapter supports context over intercepted formal reads",context.ownerID == "owner")
        let match = try await api.match(sourceID:"synthetic",role:"original",checksum:String(repeating:"a",count:40))
        try check("read-only checksum lookup works",match == nil)
        let client = ImmichClient(serverURL:base,apiKey:"synthetic",session:session,allowUploads:true)
        try await client.ping();try await client.getMe()
        let signedIn = try await ImmichAuthentication.signIn(server:base,email:"fixture@example.invalid",password:"synthetic-password",configuration:config)
        try check("read-only build permits verified account sign-in",ImmichAuthentication.isSession(signedIn))
        let before = ReadOnlyProtocol.trace().count
        try await rejected("real adapter blocks DELETE before transport") {try await api.trash(UUID().uuidString)}
        try await rejected("real adapter blocks restore before transport") {try await api.restore(UUID().uuidString)}
        try await rejected("legacy metadata mutation blocked before transport") {_ = try await client.updateAsset(assetId:UUID().uuidString,update:ImmichClient.UpdateAssetDto())}
        try await rejected("raw upload permission cannot bypass build lock") {
            _ = try await client.uploadAsset(fileURL:URL(fileURLWithPath:"/nonexistent-synthetic"),sha1Hex:nil,deviceId:"synthetic",deviceAssetId:"synthetic",filename:"synthetic.jpg",fileCreatedAt:Date(),fileModifiedAt:Date(),durationSeconds:nil,isFavorite:nil,livePhotoVideoId:nil,metadata:[])
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ib-readonly-"+UUID().uuidString)
        defer{try? FileManager.default.removeItem(at:root)}
        let safety = try DeletionSafetyController(store:DeletionSafetyFileStore(url:root.appendingPathComponent("state.json")))
        try await rejected("executor cannot enable deletion") {try await safety.setEnabled(true)}
        let backend = NoWriteBackend()
        try await rejected("execution cannot bypass build lock with a plan ID") {try await safety.execute(planID:UUID(),backend:backend)}
        try await rejected("restoration cannot bypass build lock") {try await safety.restore([],backend:backend)}
        let backendCalls = await backend.count()
        try check("rejected executor operations never reach backend",backendCalls == 0)
        var uploadOptions = ImmichUploadOptions(serverURL:base,apiKey:"synthetic",deviceId:"synthetic")
        uploadOptions.allowUploads = true
        let fileResult = FileImmichSyncer().run(options:FileImmichSyncOptions(sources:[URL(fileURLWithPath:"/nonexistent-synthetic")],immich:uploadOptions,updateChanged:true,requestTimeoutSeconds:1),progress:{_ in},runState:{.running})
        try check("file upload remains locked despite explicit upload permission",fileResult.errorCount == 1 && fileResult.scannedFiles == 0)
        try check("all rejected mutations produced zero HTTP requests",ReadOnlyProtocol.trace().count == before)
        try check("HTTP allowlist rejects all destructive variants",["DELETE","PUT","PATCH","POST"].allSatisfy {method in
            do{try TestEnvironmentBoundary.requireRequest(method,path:"assets",base:base,session:session);return false}catch{return true}
        })
        let recoveryFile = root.appendingPathComponent("recovery.json")
        let recoverySafety = try DeletionSafetyController(store:DeletionSafetyFileStore(url:recoveryFile))
        let recoveryPhotos = ReadOnlyRecoveryPhotos()
        let recoveryService = ForwardSyncService(safety:recoverySafety,photos:recoveryPhotos,api:api)
        try await recoveryService.enroll()
        await recoverySafety.reportFailure(DeletionSafetyError.unsafeObservation)
        await recoveryPhotos.setFailure(true)
        do {_ = try await recoveryService.recoverReadOnlyMatchingIfPossible();throw DeletionSafetyError.invalidTargets}catch{}
        let failedRecovery = await recoverySafety.snapshot()
        try check("failed prerequisite recheck preserves matching pause",failedRecovery.pausedReason != nil)
        await recoveryPhotos.setFailure(false)
        let recovered = try await recoveryService.recoverReadOnlyMatchingIfPossible()
        let healthyRecovery = await recoverySafety.snapshot()
        try check("healthy read-only recheck resumes matching without enabling deletion",recovered && healthyRecovery.pausedReason == nil && !healthyRecovery.enabled && healthyRecovery.operations.isEmpty)
        var noAdoption = healthyRecovery.catalog!
        noAdoption.mappings = [ForwardResourceMapping(sourceID:"A",role:"original",remoteID:UUID().uuidString,checksum:"h",livePhotoVideoID:nil,managed:false)]
        noAdoption.automaticallyManageVerifiedMatches()
        try check("automatic management policy cannot grant rights in a read-only build",!noAdoption.mappings[0].managed)
        try await recoverySafety.stop()
        let userStop = try await recoveryService.recoverReadOnlyMatchingIfPossible()
        try check("manual stop is never automatically cleared",!userStop)
        do { _ = try await api.filenameCandidates("synthetic.jpg"); throw DeletionSafetyError.invalidTargets }
        catch { try check("diagnostic search cannot bypass the read-only endpoint boundary",error as? DeletionSafetyError == .productionReadOnly) }
        do { _ = try await recoveryService.resumeDeletion(); throw DeletionSafetyError.invalidTargets }
        catch { try check("explicit resume cannot unlock a read-only build",error as? DeletionSafetyError == .productionReadOnly) }
        try await rejected("historical remote archive cannot bypass the read-only build") {try await recoveryService.archiveMissingRemotes(expectedIDs:[])}
        var recorded = try DeletionSafetyFileStore(url:recoveryFile).load()
        recorded.pausedReason = DeletionSafetyError.unsafeObservation.localizedDescription
        recorded.operations = [DeletionOperation(planID:UUID(),scope:recorded.scope!,target:DeletionTarget(sourceIDs:["A"],remoteID:UUID().uuidString,checksum:"h"),requestedAt:Date(),status:.requested)]
        try check("unconfirmed requests prohibit automatic pause recovery",!recorded.canRecoverReadOnlyMatching)
        recorded.operations = []
        try check("clean read-only pause remains eligible for verification",recorded.canRecoverReadOnlyMatching)
        recorded.pausedReason = "短时间累计删除数量或比例超限"
        try check("mass-deletion warning is never automatically cleared",!recorded.canRecoverReadOnlyMatching)
        recorded.pausedReason = DeletionSafetyError.unsafeObservation.localizedDescription
        recorded.catalog!.knownDeletedIDs = ["deleted-source"]
        try check("deletion evidence prohibits automatic pause recovery",!recorded.canRecoverReadOnlyMatching)
        print("Read-only checks: \(checks); failures: 0. All network intercepted; no PhotoKit or credentials accessed.")
    }
}
