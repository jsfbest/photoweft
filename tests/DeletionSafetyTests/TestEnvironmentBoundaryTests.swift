import XCTest
@testable import DeletionSafety

final class TestEnvironmentBoundaryTests:XCTestCase {
    func testKnownProductionPortAndRemoteServersAreAlwaysRejected() {
        for text in ["http://127.0.0.1:2283","http://localhost:2283","https://photos.example.com","http://192.168.1.5:32400","https://10.0.0.1:32400","http://127.0.0.1:32399","http://127.0.0.1:32500"] {
            XCTAssertFalse(TestEnvironmentBoundary.permits(URL(string:text)!),text)
        }
    }
    func testOnlyDedicatedLoopbackTestPortsArePermitted() {
        for text in ["http://127.0.0.1:32400","http://localhost:32499","https://127.0.0.1:32442"] {
            XCTAssertTrue(TestEnvironmentBoundary.permits(URL(string:text)!))
        }
    }
    func testMockHostRequiresExplicitInterceptingTransport() {
        let url = URL(string:"https://test.invalid")!
        XCTAssertFalse(TestEnvironmentBoundary.permits(url))
        XCTAssertTrue(TestEnvironmentBoundary.permits(url,mockedTransport:true))
        XCTAssertFalse(TestEnvironmentBoundary.permits(URL(string:"https://photos.example.com")!,mockedTransport:true))
    }
    func testNormalMacUserCannotAuthorizeOrReadPhotosInTestBuild() {
        for name in ["ordinary-user","root","admin","immibridge-test-2",""] {
            XCTAssertFalse(TestEnvironmentBoundary.dedicatedPhotosUser(name))
        }
        XCTAssertTrue(TestEnvironmentBoundary.dedicatedPhotosUser("immibridge-test"))
    }
}
