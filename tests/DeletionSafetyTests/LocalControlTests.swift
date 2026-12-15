import XCTest
import Darwin
@testable import DeletionSafety

actor ControlTestCounter {
    var count = 0
    func handle(_ request: ImmiBridgeControlRequest) -> ImmiBridgeControlResponse {
        count += 1
        return ImmiBridgeControlResponse(requestID:request.id,ok:true,message:request.command.rawValue)
    }
    func value() -> Int {count}
}

final class LocalControlTests:XCTestCase {
    func fixture() throws -> (URL,URL,URL) {
        let root = URL(fileURLWithPath:"/tmp/ibctl-" + String(UUID().uuidString.prefix(8)),isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        return(root,root.appendingPathComponent("ctl.sock"),root.appendingPathComponent("endpoint.json"))
    }
    func testRealUnixRoundTripIsLocalAndHasOwnerOnlyPermissions() async throws {
        let (root,socket,endpoint) = try fixture();defer {try? FileManager.default.removeItem(at:root)}
        let counter = ControlTestCounter()
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) { await counter.handle($0) }
        try server.start();defer {server.stop()}
        let request = ImmiBridgeControlRequest(command:.status)
        let reply = try await Task.detached {try ImmiBridgeLocalClient.send(request,endpointFile:endpoint)}.value
        XCTAssertTrue(reply.ok);XCTAssertEqual(reply.requestID,request.id)
        for path in [socket.path,endpoint.path] {
            let attrs = try FileManager.default.attributesOfItem(atPath:path)
            XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue,0o600)
        }
        let count = await counter.value();XCTAssertEqual(count,1)
    }
    func testSecondServerCannotUnlinkRunningSocketEvenWithDifferentLease() async throws {
        let (root,socket,endpoint) = try fixture();defer {try? FileManager.default.removeItem(at:root)}
        let counter = ControlTestCounter()
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) {await counter.handle($0)}
        try server.start();defer {server.stop()}
        let other = ImmiBridgeLocalServer(socketURL:socket,endpointFile:root.appendingPathComponent("other.json")) {await counter.handle($0)}
        XCTAssertThrowsError(try other.start())
        let reply = try await Task.detached {try ImmiBridgeLocalClient.send(.init(command:.status),endpointFile:endpoint)}.value
        XCTAssertTrue(reply.ok)
    }
    func testBadProtocolVersionCannotReachCommandDispatcher() async throws {
        let (root,socket,endpoint) = try fixture();defer {try? FileManager.default.removeItem(at:root)}
        let counter = ControlTestCounter()
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) {await counter.handle($0)}
        try server.start();defer {server.stop()}
        var request = ImmiBridgeControlRequest(command:.deletionSet);request.version = 2;request.enabled = true;request.confirm = true
        let input = request
        let reply = try await Task.detached {try ImmiBridgeLocalClient.send(input,endpointFile:endpoint)}.value
        XCTAssertFalse(reply.ok);XCTAssertEqual(reply.code,"protocol_mismatch")
        let count = await counter.value();XCTAssertEqual(count,0)
    }
    func testUnsafeEndpointPermissionsAreRejectedBeforeDispatch() async throws {
        let (root,socket,endpoint) = try fixture();defer {try? FileManager.default.removeItem(at:root)}
        let counter = ControlTestCounter()
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) {await counter.handle($0)}
        try server.start();defer {server.stop()}
        try FileManager.default.setAttributes([.posixPermissions:0o644],ofItemAtPath:endpoint.path)
        do {_ = try ImmiBridgeLocalClient.send(.init(command:.status),endpointFile:endpoint);XCTFail()}catch{}
        let count = await counter.value();XCTAssertEqual(count,0)
    }
    func testExistingRegularFileIsNeverRemovedAsStaleSocket() throws {
        let (root,socket,endpoint) = try fixture();defer {try? FileManager.default.removeItem(at:root)}
        try Data("keep-me".utf8).write(to:socket)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:socket.path)
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) {ImmiBridgeControlResponse(requestID:$0.id,ok:true,message:"")}
        XCTAssertThrowsError(try server.start())
        XCTAssertEqual(try String(contentsOf:socket),"keep-me")
    }
    func testStoppedServerRemovesOnlyItsEndpointAndReturnsNotRunning() throws {
        let (root,socket,endpoint) = try fixture();defer {try? FileManager.default.removeItem(at:root)}
        let keep = root.appendingPathComponent("keep.txt");try Data("keep".utf8).write(to:keep)
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint) {ImmiBridgeControlResponse(requestID:$0.id,ok:true,message:"")}
        try server.start();server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath:endpoint.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:keep.path))
        XCTAssertThrowsError(try ImmiBridgeLocalClient.send(.init(command:.status),endpointFile:endpoint))
    }
    func testInstanceLeaseRejectsSecondOwnerWithoutChangingState() throws {
        let (root,_,_) = try fixture();defer {try? FileManager.default.removeItem(at:root)}
        let state = root.appendingPathComponent("state.json");try Data("unchanged".utf8).write(to:state)
        var first: ImmiBridgeInstanceLease? = try ImmiBridgeInstanceLease(directory:root)
        XCTAssertNotNil(first)
        XCTAssertThrowsError(try ImmiBridgeInstanceLease(directory:root))
        XCTAssertEqual(try String(contentsOf:state),"unchanged")
        first = nil
        let next = try ImmiBridgeInstanceLease(directory:root);XCTAssertNotNil(next)
    }

    func testUnrelatedEndpointFileIsNeverOverwritten() throws {
        let (root,socket,endpoint) = try fixture();defer{try? FileManager.default.removeItem(at:root)}
        try Data("keep this unrelated file".utf8).write(to:endpoint)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:endpoint.path)
        let server = ImmiBridgeLocalServer(socketURL:socket,endpointFile:endpoint){ImmiBridgeControlResponse(requestID:$0.id,ok:true,message:"")}
        XCTAssertThrowsError(try server.start())
        XCTAssertEqual(try String(contentsOf:endpoint),"keep this unrelated file")
    }

    func testSlowSenderDoesNotGetDisconnectedByInheritedNonblockingFlag() async throws {
        let (root,socketURL,endpoint) = try fixture();defer{try? FileManager.default.removeItem(at:root)}
        let counter = ControlTestCounter()
        let server = ImmiBridgeLocalServer(socketURL:socketURL,endpointFile:endpoint){await counter.handle($0)}
        try server.start();defer{server.stop()}
        let descriptor = try JSONDecoder().decode(ImmiBridgeControlEndpoint.self,from:Data(contentsOf:endpoint))
        let response = try await Task.detached { () throws -> ImmiBridgeControlResponse in
            let fd = socket(AF_UNIX,SOCK_STREAM,0);guard fd >= 0 else{throw TestFault.network};defer{close(fd)}
            var ignore:Int32 = 1;_ = setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&ignore,socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec:2,tv_usec:0);_ = setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
            var address = sockaddr_un();address.sun_family = sa_family_t(AF_UNIX);address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            withUnsafeMutableBytes(of:&address.sun_path){$0.copyBytes(from:Array(socketURL.path.utf8)+[UInt8(0)])}
            let result = withUnsafePointer(to:&address){ptr in ptr.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
            guard result == 0 else{throw TestFault.network}
            usleep(100_000)
            var request = ImmiBridgeControlRequest(command:.status);request.session = descriptor.session
            var data = try JSONEncoder().encode(request);data.append(10)
            let written = data.withUnsafeBytes{Darwin.write(fd,$0.baseAddress!,$0.count)}
            guard written == data.count else{throw TestFault.network}
            var answer = Data();var buffer = [UInt8](repeating:0,count:4096)
            while !answer.contains(10) {
                let n = Darwin.read(fd,&buffer,buffer.count);guard n > 0 else{throw TestFault.network};answer.append(buffer,count:n)
            }
            return try JSONDecoder().decode(ImmiBridgeControlResponse.self,from:answer)
        }.value
        XCTAssertTrue(response.ok)
    }

}
