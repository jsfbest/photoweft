import Foundation
import Darwin
import Photos

final class FormalTransport: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var requests: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        Self.requests.append((request.httpMethod ?? "GET") + " " + request.url!.path)
        Self.lock.unlock()
        let body: String
        switch request.url!.lastPathComponent {
        case "ping": body = #"{"res":"pong"}"#
        case "version": body = #"{"major":3,"minor":1,"patch":0}"#
        case "me": body = #"{"id":"owner"}"#
        case "features": body = #"{"trash":true}"#
        case "config": body = #"{"trashDays":30}"#
        default: body = "{}"
        }
        client!.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
          httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(body.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
    static func trace() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }
}

@main struct FormalAcceptance {
    static var checks = 0
    static func check(_ name: String, _ value: Bool) throws {
        checks += 1
        print("[\(value ? "PASS" : "FAIL")] formal: \(name)")
        if !value { throw DeletionSafetyError.invalidTargets }
    }

    static func main() async {
        setbuf(stdout, nil)
        do { try await run() }
        catch { print("[FAIL] formal: \(error)"); exit(1) }
    }

    static func run() async throws {
        try check("unselected burst companions are optional, representative and user-selected frames stay eligible",
          ForwardPhotoKitSource.isBurstCompanion(hasBurstIdentifier:true,representsBurst:false,isSelected:false) &&
          !ForwardPhotoKitSource.isBurstCompanion(hasBurstIdentifier:true,representsBurst:true,isSelected:false) &&
          !ForwardPhotoKitSource.isBurstCompanion(hasBurstIdentifier:true,representsBurst:false,isSelected:true) &&
          !ForwardPhotoKitSource.isBurstCompanion(hasBurstIdentifier:false,representsBurst:false,isSelected:false))
        try check("PhotoKit keeps original, edited and adjustment-base paired videos together",
          ForwardPhotoKitSource.pairedVideoResourceIndices([.photo,.pairedVideo,.fullSizePhoto,.fullSizePairedVideo,.adjustmentBasePairedVideo,.adjustmentData]) == [1,3,4])
        try check("PhotoKit supports an edited-only paired video",
          ForwardPhotoKitSource.pairedVideoResourceIndices([.fullSizePhoto,.fullSizePairedVideo]) == [1])
        try check("PhotoKit does not classify ordinary videos as Live Photo pairs",
          ForwardPhotoKitSource.pairedVideoResourceIndices([.video,.fullSizeVideo,.photo]).isEmpty)
        try check("production write mode is active", TestEnvironmentBoundary.productionFullAccess && !TestEnvironmentBoundary.productionReadOnly)
        try check("formal HTTPS and private LAN endpoints permitted",
          TestEnvironmentBoundary.permitsConnection(URL(string: "https://nas.example:8001")!) &&
          TestEnvironmentBoundary.permitsConnection(URL(string: "http://192.168.1.10:2283")!))
        try check("public cleartext remains rejected",
          !TestEnvironmentBoundary.permitsConnection(URL(string: "http://203.0.113.10:2283")!))
        try check("normal macOS users may read Photos", TestEnvironmentBoundary.photosReadsAllowed("ordinary-macos-user"))

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FormalTransport.self]
        let base = URL(string: "https://formal.invalid")!
        let session = URLSession(configuration: configuration)
        let api = try ForwardImmichAPI(serverURL: base, apiKey: "synthetic-session", configuration: configuration)
        let context = try await api.context()
        try check("formal adapter verifies owner and trash configuration", context.ownerID == "owner" && context.trashDays == 30)

        do { try TestEnvironmentBoundary.requireEndpoint(base, session: session) }
        catch { throw DeletionSafetyError.testEnvironmentOnly }
        do { try TestEnvironmentBoundary.requireWritesAllowed() }
        catch { throw DeletionSafetyError.productionReadOnly }

        let remoteID = UUID().uuidString
        try await api.trash(remoteID)
        try await api.restore(remoteID)
        let trace = FormalTransport.trace()
        try check("DELETE assets reaches transport in formal mode",
          trace.contains { $0 == "DELETE /api/assets" })
        try check("trash restore reaches transport in formal mode",
          trace.contains { $0 == "POST /api/trash/restore/assets" })

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ib-formal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let safety = try DeletionSafetyController(store: DeletionSafetyFileStore(url: root.appendingPathComponent("state.json")))
        try await safety.setEnabled(true)
        let state = await safety.snapshot()
        try check("executor can enable deletion in formal mode", state.enabled)
        print("Formal checks: \(checks); failures: 0. Network intercepted; no formal service or Photos accessed.")
    }
}
