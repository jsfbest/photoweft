import XCTest
import Foundation
@testable import DeletionSafety

final class InterceptAllRequests: URLProtocol {
    static let lock = NSLock()
    static var responder: (URLRequest, Data) throws -> (Int, Any) = { _,_ in throw TestFault.network }
    static var captured: [(String,String,Data)] = []
    override class func canInit(with request:URLRequest) -> Bool {true}
    override class func canonicalRequest(for request:URLRequest) -> URLRequest {request}
    static func configure(_ handler: @escaping (URLRequest,Data) throws -> (Int,Any)) {
        lock.lock(); defer {lock.unlock()}; responder = handler; captured = []
    }
    static func requests() -> [(String,String,Data)] {lock.lock();defer{lock.unlock()};return captured}
    override func startLoading() {
        do {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer {stream.close()}; var buffer = [UInt8](repeating:0,count:4096)
                while stream.hasBytesAvailable {let n = stream.read(&buffer,maxLength:buffer.count);if n <= 0 {break};body.append(buffer,count:n)}
            }
            Self.lock.lock();Self.captured.append((request.httpMethod!,request.url!.path,body));let handler = Self.responder;Self.lock.unlock()
            guard request.url?.host == "test.invalid" else {throw TestFault.network}
            let (status,value) = try handler(request,body)
            let data = try JSONSerialization.data(withJSONObject:value)
            client!.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:["Content-Type":"application/json"])!,cacheStoragePolicy:.notAllowed)
            client!.urlProtocol(self,didLoad:data);client!.urlProtocolDidFinishLoading(self)
        } catch {client!.urlProtocol(self,didFailWithError:error)}
    }
    override func stopLoading() {}
}

final class ForwardImmichAPITests:XCTestCase {
    let id = "00000000-0000-4000-8000-000000000001"
    let sha1 = String(repeating:"a",count:40)
    func client() throws -> ForwardImmichAPI {
        let config = URLSessionConfiguration.ephemeral;config.protocolClasses = [InterceptAllRequests.self]
        return try ForwardImmichAPI(serverURL:URL(string:"https://test.invalid")!,apiKey:"synthetic-test-key",
          configuration:config,retryDelays:[0,0])
    }
    func dto() -> [String:Any] { ["id":id,"ownerId":"owner","checksum":sha1,"isTrashed":false,"libraryId":NSNull(),"livePhotoVideoId":NSNull()] }
    func install(status:Int = 200, major:Int = 3, trash:Bool = true, days:Int = 30, asset:[String:Any]? = nil) {
        let dto = asset ?? self.dto()
        InterceptAllRequests.configure { request,_ in
            if status != 200 {return (status,[:])}
            switch request.url!.path {
            case "/api/server/version":return (200,["major":major])
            case "/api/users/me":return (200,["id":"owner"])
            case "/api/server/features":return (200,["trash":trash])
            case "/api/server/config":return (200,["trashDays":days])
            default:return (200,dto)
            }
        }
    }
    func testKnownVersionAndTrashCapabilities() async throws {
        for major in [2,3] {install(major:major);let context = try await client().context();XCTAssertEqual(context.ownerID,"owner");XCTAssertEqual(context.trashDays,30)}
    }
    func testUnknownVersionDisabledTrashAndShortRetentionFailClosed() async throws {
        for scenario in 0..<3 {
            install(major:scenario == 0 ? 4 : 3,trash:scenario != 1,days:scenario == 2 ? 0 : 30)
            do {_ = try await client().context();XCTFail()}catch{}
        }
    }
    func testEveryHTTPErrorAndRedirectIsAnErrorNotAbsence() async throws {
        for status in [301,302,307,308,400,401,403,404,429,500,502,503] {
            install(status:status)
            do {_ = try await client().asset(id);XCTFail("accepted \(status)")}catch{}
            let transient = status == 408 || status == 429 || (500...599).contains(status)
            XCTAssertEqual(InterceptAllRequests.requests().count,transient ? 3:1,"status \(status)")
        }
    }
    func testTransportFailureNeverBecomesMissingAsset() async throws {
        InterceptAllRequests.configure {_,_ in throw URLError(.timedOut)}
        do {_ = try await client().asset(id);XCTFail()}catch{}
        XCTAssertEqual(InterceptAllRequests.requests().count,3)
    }
    func testSafeReadRetriesTransientFailuresAndCanRecover() async throws {
        let dto = self.dto()
        var calls = 0
        InterceptAllRequests.configure {_,_ in
            calls += 1
            if calls < 3 {throw URLError(.networkConnectionLost)}
            return (200,dto)
        }
        let remote = try await client().asset(id)
        XCTAssertEqual(remote.id,id)
        XCTAssertEqual(InterceptAllRequests.requests().count,3)
    }
    func testSafeReadExhaustionCarriesSanitizedAttemptDetails() async throws {
        InterceptAllRequests.configure {_,_ in throw URLError(.secureConnectionFailed)}
        do {_ = try await client().asset(id);XCTFail()} catch let failure as ForwardRequestFailure {
            XCTAssertEqual(failure.attempts,3)
            XCTAssertEqual(failure.errorDomain,NSURLErrorDomain)
            XCTAssertEqual(failure.errorCode,NSURLErrorSecureConnectionFailed)
            XCTAssertFalse(failure.summary.contains("test.invalid"))
            XCTAssertFalse(failure.summary.contains("synthetic-test-key"))
        }
        XCTAssertEqual(InterceptAllRequests.requests().count,3)
    }
    func testDestructiveRequestsAreNeverRetriedAfterTransportFailure() async throws {
        for operation in ["trash","restore"] {
            InterceptAllRequests.configure {_,_ in throw URLError(.networkConnectionLost)}
            do {
                if operation == "trash" {try await client().trash(id)}
                else {try await client().restore(id)}
                XCTFail(operation)
            } catch {}
            XCTAssertEqual(InterceptAllRequests.requests().count,1,operation)
        }
    }
    func testOnlyExactAssetGet404HasExplicitMissingClassification() async throws {
        for status in [401,403,404,429,503] {
            install(status:status)
            do {_ = try await client().asset(id);XCTFail()} catch {
                XCTAssertEqual(error as? ForwardImmichError,status == 404 ? .assetNotFound(id):nil)
            }
            do {_ = try await client().context();XCTFail()} catch {XCTAssertNil(error as? ForwardImmichError)}
        }
    }
    func testImmich400NotFoundOrReadAccessMessageStaysAmbiguous() async throws {
        let id = self.id
        InterceptAllRequests.configure {_,_ in (400,["message":"Not found or no asset.read access"])}
        do {_ = try await client().asset(id);XCTFail()} catch {XCTAssertEqual(error as? ForwardImmichError,.assetUnavailable(id))}
        do {_ = try await client().context();XCTFail()} catch {XCTAssertNil(error as? ForwardImmichError)}
        InterceptAllRequests.configure {_,_ in (400,["message":"invalid query"])}
        do {_ = try await client().asset(id);XCTFail()} catch {XCTAssertNil(error as? ForwardImmichError)}
    }
    func testTrashAlwaysSendsFalseForceAndOnlyExactIDs() async throws {
        install();try await client().trash(id)
        let captured = InterceptAllRequests.requests();XCTAssertEqual(captured.count,1)
        XCTAssertEqual(captured[0].0,"DELETE");XCTAssertEqual(captured[0].1,"/api/assets")
        let body = try JSONSerialization.jsonObject(with:captured[0].2) as! [String:Any]
        XCTAssertEqual(body["ids"] as? [String],[id]);XCTAssertEqual(body["force"] as? Bool,false)
    }
    func testRestoreOnlySpecificAssetsNeverRestoreAllOrEmptyTrash() async throws {
        install();try await client().restore(id)
        let captured = InterceptAllRequests.requests();XCTAssertEqual(captured[0].1,"/api/trash/restore/assets")
        let body = try JSONSerialization.jsonObject(with:captured[0].2) as! [String:Any]
        XCTAssertEqual(body["ids"] as? [String],[id])
    }
    func testMalformedAssetsAndMissingRequiredFieldsRejected() async throws {
        for field in ["id","ownerId","checksum","isTrashed","libraryId","livePhotoVideoId"] {
            var dto = dto();dto.removeValue(forKey:field);install(asset:dto)
            do {_ = try await client().asset(id);XCTFail("accepted missing \(field)")}catch{}
        }
        var wrong = dto();wrong["libraryId"] = 123;install(asset:wrong)
        do {_ = try await client().asset(id);XCTFail()}catch{}
    }
    func testChecksumNormalizationAndRejection() throws {
        let bytes = Data(repeating:0xaa,count:20)
        XCTAssertEqual(try ForwardImmichAPI.hexChecksum(bytes.base64EncodedString()),sha1)
        XCTAssertEqual(try ForwardImmichAPI.hexChecksum(sha1.uppercased()),sha1)
        for bad in ["", "filename.jpg", String(repeating:"z",count:40), Data([1,2,3]).base64EncodedString()] {
            XCTAssertThrowsError(try ForwardImmichAPI.hexChecksum(bad))
        }
    }
    func testUnsafeURLsAndCredentialsCannotConstructClient() throws {
        for value in ["http://nas.example:2283","https://user:password@test.invalid","https://test.invalid?token=x","https://test.invalid/#secret","file:///tmp/test"] {
            XCTAssertThrowsError(try ForwardImmichAPI(serverURL:URL(string:value)!,apiKey:"key"))
        }
        XCTAssertThrowsError(try ForwardImmichAPI(serverURL:URL(string:"https://test.invalid")!,apiKey:""))
    }
    func testInvalidAssetIDCannotIssueRequest() async throws {
        install()
        for value in ["", "../trash/empty", "a/b"] {
            do {try await client().trash(value);XCTFail()}catch{}
            do {try await client().restore(value);XCTFail()}catch{}
        }
        XCTAssertTrue(InterceptAllRequests.requests().isEmpty)
    }
    func testMatchingUsesChecksumAndVerifiesRemoteOwnership() async throws {
        let id = self.id;let sha1 = self.sha1;let dto = self.dto()
        InterceptAllRequests.configure { request, body in
            switch request.url!.path {
            case "/api/server/version":return (200,["major":3])
            case "/api/users/me":return (200,["id":"owner"])
            case "/api/server/features":return (200,["trash":true])
            case "/api/server/config":return (200,["trashDays":30])
            case "/api/assets/bulk-upload-check":
                let payload = try JSONSerialization.jsonObject(with:body) as! [String:Any]
                let rows = payload["assets"] as! [[String:Any]]
                XCTAssertEqual(rows[0]["checksum"] as? String,sha1)
                return (200,["results":[["id":"source:original","action":"reject","reason":"duplicate","assetId":id,"isTrashed":false]]])
            default:return (200,dto)
            }
        }
        let mapping = try await client().match(sourceID:"source",role:"original",checksum:sha1)
        XCTAssertEqual(mapping?.remoteID,id);XCTAssertEqual(mapping?.managed,false)
        XCTAssertFalse(InterceptAllRequests.requests().contains{$0.1 == "/api/search/metadata" || $0.1 == "/api/assets/exist"})
    }
    func testRedirectDelegateRejectsCredentialForwarding() throws {
        let policy = ForwardNoRedirectDelegate()
        let session = URLSession(configuration:.ephemeral)
        let task = session.dataTask(with:URL(string:"https://test.invalid")!)
        let response = HTTPURLResponse(url:URL(string:"https://test.invalid")!,statusCode:302,httpVersion:nil,headerFields:nil)!
        var decided = false
        policy.urlSession(session,task:task,willPerformHTTPRedirection:response,newRequest:URLRequest(url:URL(string:"https://untrusted.invalid")!)) { next in
            decided = true;XCTAssertNil(next)
        }
        XCTAssertTrue(decided);session.invalidateAndCancel()
    }

    func testFilenameDiagnosticsIncludeTrashAndIgnoreOtherAccountsAndPartialNames() async throws {
        let id = self.id;let checksum = self.sha1
        InterceptAllRequests.configure { request, body in
            switch request.url!.path {
            case "/api/server/version":return (200,["major":3])
            case "/api/users/me":return (200,["id":"owner"])
            case "/api/server/features":return (200,["trash":true])
            case "/api/server/config":return (200,["trashDays":30])
            default:
                XCTAssertEqual(request.httpMethod,"POST")
                XCTAssertEqual(request.url!.path,"/api/search/metadata")
                let payload = try JSONSerialization.jsonObject(with:body) as! [String:Any]
                XCTAssertEqual(payload["withDeleted"] as? Bool,true)
                return (200,["assets":["nextPage":NSNull(),"items":[
                  ["id":id,"ownerId":"owner","originalFileName":"IMG_1.JPG","checksum":checksum,"isTrashed":true,"libraryId":NSNull()],
                  ["id":id,"ownerId":"another-user","originalFileName":"IMG_1.JPG","checksum":checksum,"isTrashed":false,"libraryId":NSNull()],
                  ["id":id,"ownerId":"owner","originalFileName":"prefix_IMG_1.JPG","checksum":checksum,"isTrashed":false,"libraryId":NSNull()]]]])
            }
        }
        let rows = try await client().filenameCandidates("IMG_1.JPG")
        XCTAssertEqual(rows.count,1);XCTAssertTrue(rows[0].isTrashed)
        XCTAssertFalse(InterceptAllRequests.requests().contains {$0.0 == "DELETE" || $0.1.contains("restore")})
    }

    func testExternalFlagCannotBeBypassedWithNullLibraryID() async throws {
        var external = dto();external["isExternal"] = true;install(asset:external)
        let remote = try await client().asset(id)
        XCTAssertFalse(remote.isInternal)
    }

    func testFilenameDiagnosticsReadEveryPageAndDeduplicateIDs() async throws {
        let id = self.id;let hash = self.sha1
        InterceptAllRequests.configure { request, body in
            switch request.url!.path {
            case "/api/server/version":return (200,["major":3])
            case "/api/users/me":return (200,["id":"owner"])
            case "/api/server/features":return (200,["trash":true])
            case "/api/server/config":return (200,["trashDays":30])
            default:
                let page = (try JSONSerialization.jsonObject(with:body) as! [String:Any])["page"] as! Int
                return (200,["assets":["nextPage":page == 1 ? "2" as Any:NSNull(),"items":[
                  ["id":id,"ownerId":"owner","originalFileName":"IMG_1.JPG","checksum":hash,"isTrashed":true,"libraryId":NSNull()]]]])
            }
        }
        let rows = try await client().filenameCandidates("IMG_1.JPG")
        XCTAssertEqual(rows.count,1)
        XCTAssertEqual(InterceptAllRequests.requests().filter {$0.1 == "/api/search/metadata"}.count,2)
    }

    func testCyclicDiagnosticPaginationIsRejected() async throws {
        InterceptAllRequests.configure { request,_ in
            switch request.url!.path {
            case "/api/server/version":return (200,["major":3])
            case "/api/users/me":return (200,["id":"owner"])
            case "/api/server/features":return (200,["trash":true])
            case "/api/server/config":return (200,["trashDays":30])
            default:return (200,["assets":["nextPage":"1","items":[]]])
            }
        }
        do {_ = try await client().filenameCandidates("IMG_1.JPG");XCTFail()}
        catch {XCTAssertEqual(error as? DeletionSafetyError,.unsafeObservation)}
    }
}
