import XCTest
@testable import DeletionSafety

final class AuthenticationTests: XCTestCase {
    func config() -> URLSessionConfiguration {let c = URLSessionConfiguration.ephemeral;c.protocolClasses = [InterceptAllRequests.self];return c}
    let base = URL(string:"https://test.invalid")!
    func testAPIKeyAndSessionHeadersAreMutuallyExclusive() throws {
        var r = URLRequest(url:base)
        r.setValue("old",forHTTPHeaderField:"Authorization")
        try ImmichAuthentication.apply("synthetic-key",to:&r)
        XCTAssertEqual(r.value(forHTTPHeaderField:"x-api-key"),"synthetic-key");XCTAssertNil(r.value(forHTTPHeaderField:"Authorization"))
        try ImmichAuthentication.apply(ImmichAuthentication.sessionCredential("synthetic-token"),to:&r)
        XCTAssertEqual(r.value(forHTTPHeaderField:"Authorization"),"Bearer synthetic-token");XCTAssertNil(r.value(forHTTPHeaderField:"x-api-key"))
    }
    func testMalformedAndHeaderInjectionCredentialsFailClosed() {
        for value in ["","bad\nkey",ImmichAuthentication.sessionCredential("bad\r\ntoken"),"immibridge-session-v1:!"] {
            var r = URLRequest(url:base);XCTAssertThrowsError(try ImmichAuthentication.apply(value,to:&r))
        }
    }
    func testPasswordLoginVerifiesIdentityBeforeReturningSession() async throws {
        InterceptAllRequests.configure {r,body in
            if r.url!.path == "/api/auth/login" {
                XCTAssertNil(r.value(forHTTPHeaderField:"x-api-key"));XCTAssertNil(r.value(forHTTPHeaderField:"Authorization"))
                let dto = try JSONSerialization.jsonObject(with:body) as! [String:String]
                XCTAssertEqual(dto,["email":"fixture@example.invalid","password":"synthetic-password"])
                return (201,["accessToken":"synthetic-session"])
            }
            XCTAssertEqual(r.url!.path,"/api/users/me")
            XCTAssertEqual(r.value(forHTTPHeaderField:"Authorization"),"Bearer synthetic-session")
            XCTAssertNil(r.value(forHTTPHeaderField:"x-api-key"))
            return (200,["id":"owner"])
        }
        let credential = try await ImmichAuthentication.signIn(server:base,email:" fixture@example.invalid ",password:"synthetic-password",configuration:config())
        XCTAssertTrue(ImmichAuthentication.isSession(credential))
        XCTAssertFalse(credential.contains("synthetic-password"))
        XCTAssertEqual(InterceptAllRequests.requests().count,2)
    }
    func testUnauthorizedIsNotRetriedAndDoesNotEchoBody() async throws {
        InterceptAllRequests.configure {_,_ in (401,["message":"private-body-value"])}
        do {_ = try await ImmichAuthentication.signIn(server:base,email:"e",password:"p",configuration:config());XCTFail()}
        catch {XCTAssertFalse(error.localizedDescription.contains("private-body-value"))}
        XCTAssertEqual(InterceptAllRequests.requests().count,1)
    }
    func testMissingTokenAndFailedIdentityDoNotProduceSavedSession() async throws {
        for missingToken in [true,false] {
            InterceptAllRequests.configure {r,_ in
                if r.url!.path.hasSuffix("login") {return (201,missingToken ? [:]:["accessToken":"synthetic"])}
                return (401,[:])
            }
            do {_ = try await ImmichAuthentication.signIn(server:base,email:"e",password:"p",configuration:config());XCTFail()}catch{}
        }
    }
    func testRedirectLoginIsRejectedWithoutSendingCredentialsToSecondHost() async throws {
        InterceptAllRequests.configure {_,_ in (302,["location":"https://other.invalid"])}
        do {_ = try await ImmichAuthentication.signIn(server:base,email:"e",password:"p",configuration:config());XCTFail()}catch{}
        XCTAssertEqual(InterceptAllRequests.requests().count,1)
    }
    func testForwardAdapterUsesBearerForAllReadRequests() async throws {
        InterceptAllRequests.configure {r,_ in
            XCTAssertEqual(r.value(forHTTPHeaderField:"Authorization"),"Bearer synthetic-session")
            XCTAssertNil(r.value(forHTTPHeaderField:"x-api-key"))
            switch r.url!.lastPathComponent {
            case "version":return (200,["major":3])
            case "me":return (200,["id":"owner"])
            case "features":return (200,["trash":true])
            default:return (200,["trashDays":30])
            }
        }
        let api = try ForwardImmichAPI(serverURL:base,apiKey:ImmichAuthentication.sessionCredential("synthetic-session"),configuration:config())
        let context = try await api.context();XCTAssertEqual(context.ownerID,"owner")
    }
    func testBlankLoginHasNoNetworkSideEffects() async throws {
        InterceptAllRequests.configure {_,_ in XCTFail();return (500,[:])}
        do {_ = try await ImmichAuthentication.signIn(server:base,email:" ",password:"",configuration:config());XCTFail()}catch{}
        XCTAssertTrue(InterceptAllRequests.requests().isEmpty)
    }
}
