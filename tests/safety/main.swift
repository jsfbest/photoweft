import Foundation

final class SyntheticProtocol:URLProtocol {
    static let lock = NSLock()
    static var paths:[String] = []
    static var created = false
    static var failBulk = false
    static var major = 3
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open();defer{stream.close()};var buffer = [UInt8](repeating:0,count:4096)
            while stream.hasBytesAvailable {let n = stream.read(&buffer,maxLength:buffer.count);if n<=0{break};data.append(buffer,count:n)}
        }
        let path = request.url!.path
        Self.lock.lock();Self.paths.append(path);Self.lock.unlock()
        if path == "/api/assets/bulk-upload-check" && Self.failBulk {
            client!.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:503,httpVersion:nil,headerFields:nil)!,cacheStoragePolicy:.notAllowed)
            client!.urlProtocol(self,didLoad:Data("{}".utf8));client!.urlProtocolDidFinishLoading(self);return
        }
        let body:[String:Any]
        switch path {
        case "/api/server/version":body = ["major":Self.major]
        case "/api/assets/bulk-upload-check":
            let dto = try! JSONSerialization.jsonObject(with:data) as! [String:Any]
            let assets = dto["assets"] as! [[String:Any]]
            body = ["results":assets.map { row -> [String:Any] in
                if Self.created {return ["id":row["id"]!,"action":"accept"]}
                return ["id":row["id"]!,"action":"reject","reason":"duplicate","assetId":"existing","isTrashed":true]
            }]
        case "/api/assets":body = ["id":"new","status":"created"]
        default:
            client!.urlProtocol(self,didFailWithError:URLError(.unsupportedURL));return
        }
        client!.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
        client!.urlProtocol(self,didLoad:try! JSONSerialization.data(withJSONObject:body));client!.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

var failures = 0
func check(_ message:String,_ predicate:Bool) {print("[\(predicate ? "PASS":"FAIL")] \(message)");if !predicate{failures += 1}}
let root = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
let file = root.appendingPathComponent("synthetic.jpg");try Data("synthetic-test-only".utf8).write(to:file)
let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [SyntheticProtocol.self]
func client()->ImmichClient {ImmichClient(serverURL:URL(string:"https://test.invalid")!,apiKey:"synthetic",session:URLSession(configuration:config),allowUploads:true)}
for major in [2,3] {
    SyntheticProtocol.major = major;SyntheticProtocol.created = false;SyntheticProtocol.paths = []
    let capture = ForwardUploadCapture()
    let options = ImmichUploadOptions(serverURL:URL(string:"https://test.invalid")!,apiKey:"synthetic",deviceId:"test",checksumPrecheck:false)
    try __safetyPipeline(options:options,client:client(),file:file,ids:["A","A:pairedVideo","B:video","A:edited"],capture:capture)
    let events = capture.snapshot()
    check("v\(major): duplicate callbacks cover photo, video, Live Photo and edited resources",events.count == 4)
    check("v\(major): duplicates never gain automatic deletion ownership",events.allSatisfy{!$0.created})
    check("v\(major): checksum is captured for every variant",events.allSatisfy{$0.checksum == (try! sha1HexFile(file))})
    check("v\(major): duplicate check sends no uploads or legacy lookup",!SyntheticProtocol.paths.contains("/api/assets") && !SyntheticProtocol.paths.contains("/api/assets/exist") && !SyntheticProtocol.paths.contains("/api/search/metadata"))
}
SyntheticProtocol.created = true;SyntheticProtocol.paths = []
let newCapture = ForwardUploadCapture()
var options = ImmichUploadOptions(serverURL:URL(string:"https://test.invalid")!,apiKey:"synthetic",deviceId:"test")
try __safetyPipeline(options:options,client:client(),file:file,ids:["new"],capture:newCapture)
check("created uploads retain original upload path and emit provenance",newCapture.snapshot().first?.created == true && SyntheticProtocol.paths.filter{$0 == "/api/assets"}.count == 1)
SyntheticProtocol.paths = []
options.suppressedSourceIDs = ["A"]
let suppressed = ForwardUploadCapture()
try __safetyPipeline(options:options,client:client(),file:file,ids:["A","A:pairedVideo","A:edited"],capture:suppressed)
check("remote tombstone suppresses every resource variant without network",suppressed.snapshot().isEmpty && SyntheticProtocol.paths.isEmpty)
SyntheticProtocol.created = false;SyntheticProtocol.paths = []
let ordinary = __dupTestPass(label:"unchanged-default-upload",options:ImmichUploadOptions(serverURL:URL(string:"https://test.invalid")!,apiKey:"synthetic",deviceId:"test",checksumPrecheck:false),client:client(),files:[(file,"ordinary")])
check("default upload without safety callbacks retains checksum dedup and mapping",ordinary.persisted["ordinary"] == "existing" && ordinary.dupSkips == 1)
SyntheticProtocol.failBulk = true
let failedCapture = ForwardUploadCapture()
do {
    try __safetyPipeline(options:ImmichUploadOptions(serverURL:URL(string:"https://test.invalid")!,apiKey:"synthetic",deviceId:"test"),client:client(),file:file,ids:["fault"],capture:failedCapture)
    check("reported upload errors latch the run even when result counters miss them",false)
} catch {
    check("reported upload errors latch the run even when result counters miss them",failedCapture.hasFailures() && failedCapture.snapshot().isEmpty)
}
SyntheticProtocol.paths = []
let blockedUpload = DispatchSemaphore(value:0)
Task {
    let readonlyClient = ImmichClient(serverURL:URL(string:"https://test.invalid")!,apiKey:"synthetic",session:URLSession(configuration:config))
    do {
        _ = try await readonlyClient.uploadAsset(fileURL:file,sha1Hex:nil,deviceId:"test",deviceAssetId:"blocked",filename:"synthetic.jpg",fileCreatedAt:Date(),fileModifiedAt:Date(),durationSeconds:nil,isFavorite:nil,livePhotoVideoId:nil,metadata:[])
        check("upload permission defaults off and makes zero requests",false)
    } catch {
        check("upload permission defaults off and makes zero requests",error as? DeletionSafetyError == .uploadsDisabled && SyntheticProtocol.paths.isEmpty)
    }
    blockedUpload.signal()
}
blockedUpload.wait()
SyntheticProtocol.paths = []
let replacementBlocked = DispatchSemaphore(value:0)
Task {
    do {try await client().deleteAssets(assetIds:["existing"]);check("legacy upload replacement cannot bypass deletion review",false)}
    catch {check("legacy upload replacement cannot bypass deletion review",error as? DeletionSafetyError == .approvalRequired && SyntheticProtocol.paths.isEmpty)}
    replacementBlocked.signal()
}
replacementBlocked.wait()
print("Pipeline checks: 14; failures: \(failures). All HTTP requests intercepted; no Photos API was invoked.")
exit(failures == 0 ? 0:1)
