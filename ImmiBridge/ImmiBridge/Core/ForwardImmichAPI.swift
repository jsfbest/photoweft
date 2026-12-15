import Foundation

enum ForwardImmichError: Error, Equatable {
    case assetNotFound(String), assetUnavailable(String)
    var assetID:String {switch self {case .assetNotFound(let id),.assetUnavailable(let id):return id}}
    var accessAmbiguous:Bool {if case .assetUnavailable = self {return true};return false}
}

final class ForwardNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

final class ForwardImmichAPI: ForwardImmichConnection, @unchecked Sendable {
    private enum RequestRetryPolicy { case none, safeRead }

    let serverIdentity: String
    private let baseURL: URL
    private let key: String
    private let retryDelays: [TimeInterval]
    private let ownerLock = NSLock()
    private var validatedOwnerID: String?
    private func cachedOwner() -> String? { ownerLock.lock(); defer { ownerLock.unlock() }; return validatedOwnerID }
    private func rememberOwner(_ id: String) { ownerLock.lock(); defer { ownerLock.unlock() }; validatedOwnerID = id }
    private var session: URLSession!

    init(serverURL: URL, apiKey: String, configuration: URLSessionConfiguration = .ephemeral,
         retryDelays: [TimeInterval] = [1, 3]) throws {
        let mockedTransport = TestEnvironmentBoundary.usesMockTransport(configuration)
        guard let components = URLComponents(url: serverURL, resolvingAgainstBaseURL: false),
              components.scheme != nil, components.host != nil,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              (TestEnvironmentBoundary.productionAccess ? TestEnvironmentBoundary.permitsConnection(serverURL,mockedTransport:mockedTransport) : (components.scheme?.lowercased() == "https" || ["localhost","127.0.0.1","::1","[::1]"].contains(components.host ?? ""))),
              !apiKey.isEmpty, retryDelays.allSatisfy({$0 >= 0 && $0 <= 30}) else { throw DeletionSafetyError.scopeChanged }
        let api = serverURL.lastPathComponent == "api" ? serverURL : serverURL.appendingPathComponent("api")
        self.baseURL = api
        self.serverIdentity = api.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.key = apiKey
        self.retryDelays = retryDelays
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration, delegate: ForwardNoRedirectDelegate(), delegateQueue: nil)
        try TestEnvironmentBoundary.requireReadEndpoint(api, session: self.session)
    }

    deinit { session?.invalidateAndCancel() }

    private static func isRetryableHTTPStatus(_ status: Int) -> Bool {
        status == 408 || status == 429 || (500...599).contains(status)
    }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil,
                         retryPolicy: RequestRetryPolicy = .none) async throws -> Data {
        try Task.checkCancellation()
        try TestEnvironmentBoundary.requireRequest(method,path:path,base:baseURL,session:session)
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        try ImmichAuthentication.apply(key,to:&request)
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let maxAttempts = retryDelays.count + 1
        for attempt in 1...maxAttempts {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {throw DeletionSafetyError.unsafeObservation}
                if method == "GET", path.hasPrefix("assets/"), UUID(uuidString:String(path.dropFirst(7))) != nil {
                    let id = String(path.dropFirst(7))
                    if http.statusCode == 404 {throw ForwardImmichError.assetNotFound(id)}
                    // Immich intentionally obscures existence behind its asset.read permission check.
                    // Preserve this ambiguity; it is never source-deletion evidence or an automatic archive.
                    if http.statusCode == 400,
                       let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
                       object["message"] as? String == "Not found or no asset.read access" {
                        throw ForwardImmichError.assetUnavailable(id)
                    }
                }
                if (200..<300).contains(http.statusCode) {return data}
                if retryPolicy == .safeRead, Self.isRetryableHTTPStatus(http.statusCode) {
                    if attempt < maxAttempts {
                        ForwardSyncTrace.record("network.retry: \(method) HTTP \(http.statusCode), next attempt \(attempt + 1)/\(maxAttempts)")
                        try await Task.sleep(nanoseconds:UInt64(retryDelays[attempt - 1] * 1_000_000_000))
                        continue
                    }
                    throw ForwardRequestFailure(summary:"服务器暂时不可用",
                      errorDomain:"HTTPStatus", errorCode:http.statusCode, attempts:maxAttempts)
                }
                // Do not include server bodies, URLs or keys in persisted errors.
                throw ForwardRequestFailure(summary:"HTTP 请求失败", errorDomain:"HTTPStatus",
                  errorCode:http.statusCode, attempts:attempt)
            } catch {
                if error is CancellationError || error as? ForwardImmichError != nil ||
                     error as? DeletionSafetyError != nil || error as? ForwardRequestFailure != nil {
                    throw error
                }
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {throw error}
                guard retryPolicy == .safeRead, ForwardNetworkFailurePolicy.isTransient(error) else {throw error}
                if attempt < maxAttempts {
                    ForwardSyncTrace.record("network.retry: \(method) \(ForwardNetworkFailurePolicy.summary(error)), next attempt \(attempt + 1)/\(maxAttempts)")
                    try await Task.sleep(nanoseconds:UInt64(retryDelays[attempt - 1] * 1_000_000_000))
                    continue
                }
                throw ForwardRequestFailure(error:error, attempts:maxAttempts)
            }
        }
        throw DeletionSafetyError.unsafeObservation
    }

    private func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw DeletionSafetyError.unsafeObservation }
        return object
    }

    func context() async throws -> (ownerID: String, trashDays: Int) {
        let version = try object(await request("GET", "server/version", retryPolicy:.safeRead))
        guard let major = version["major"] as? Int, [2, 3].contains(major) else { throw DeletionSafetyError.unsafeObservation }
        let me = try object(await request("GET", "users/me", retryPolicy:.safeRead))
        let features = try object(await request("GET", "server/features", retryPolicy:.safeRead))
        let config = try object(await request("GET", "server/config", retryPolicy:.safeRead))
        guard let owner = me["id"] as? String, !owner.isEmpty,
              features["trash"] as? Bool == true, let days = config["trashDays"] as? Int, days >= 7 else {
            throw DeletionSafetyError.unsafeObservation
        }
        rememberOwner(owner)
        return (owner, days)
    }

    static func hexChecksum(_ value: String) throws -> String {
        if value.count == 40, value.allSatisfy({ $0.isHexDigit && $0.isASCII }) { return value.lowercased() }
        guard let data = Data(base64Encoded: value), data.count == 20 else { throw DeletionSafetyError.remoteMismatch }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    func asset(_ id: String) async throws -> ForwardRemoteAsset {
        guard UUID(uuidString: id) != nil else { throw DeletionSafetyError.invalidTargets }
        let dto = try object(await request("GET", "assets/\(id)", retryPolicy:.safeRead))
        guard let remoteID = dto["id"] as? String, remoteID == id,
              let ownerID = dto["ownerId"] as? String, let checksum = dto["checksum"] as? String,
              let trashed = dto["isTrashed"] as? Bool,
              dto.keys.contains("libraryId"), dto.keys.contains("livePhotoVideoId"),
              (dto["libraryId"] is NSNull || dto["libraryId"] is String),
              (dto["livePhotoVideoId"] is NSNull || dto["livePhotoVideoId"] is String),
              dto["isExternal"] == nil || dto["isExternal"] is Bool else { throw DeletionSafetyError.remoteMismatch }
        return ForwardRemoteAsset(id: remoteID, ownerID: ownerID, checksum: try Self.hexChecksum(checksum),
          libraryID: dto["libraryId"] as? String, isTrashed: trashed, livePhotoVideoID: dto["livePhotoVideoId"] as? String,isExternal:dto["isExternal"] as? Bool)
    }

    func match(sourceID: String, role: String, checksum: String) async throws -> ForwardResourceMapping? {
        let owner: String
        if let cached = cachedOwner() { owner = cached } else { owner = try await context().ownerID }
        let dto = try object(await request("POST", "assets/bulk-upload-check",
          body:["assets":[["id":sourceID + ":" + role,"checksum":checksum]]], retryPolicy:.safeRead))
        guard let rows = dto["results"] as? [[String:Any]], rows.count == 1,
              rows[0]["id"] as? String == sourceID + ":" + role else { throw DeletionSafetyError.remoteMismatch }
        let row = rows[0]
        if row["action"] as? String == "accept" { return nil }
        guard row["action"] as? String == "reject", row["reason"] as? String == "duplicate",
              let remoteID = row["assetId"] as? String else { throw DeletionSafetyError.remoteMismatch }
        let remote = try await asset(remoteID)
        guard remote.ownerID == owner, remote.isInternal, remote.checksum == checksum else { throw DeletionSafetyError.remoteMismatch }
        guard !remote.isTrashed else { return nil }
        return ForwardResourceMapping(sourceID: sourceID, role: role, remoteID: remote.id, checksum: remote.checksum,
          livePhotoVideoID: remote.livePhotoVideoID, managed: false)
    }

    func trash(_ id: String) async throws {
        guard UUID(uuidString: id) != nil else { throw DeletionSafetyError.invalidTargets }
        _ = try await request("DELETE", "assets", body:["ids":[id], "force":false])
    }

    func filenameCandidates(_ filename: String) async throws -> [ForwardFilenameCandidate] {
        guard !filename.isEmpty else {throw DeletionSafetyError.invalidTargets}
        let owner: String
        if let cached = cachedOwner() {owner = cached} else {owner = try await context().ownerID}
        let stem = URL(fileURLWithPath:filename).deletingPathExtension().lastPathComponent
        var page = 1
        var results: [ForwardFilenameCandidate] = []
        var seen: [String:String] = [:]
        // Bound diagnostic work without treating a partial search as a complete result.
        while page <= 32 {
            let dto = try object(await request("POST","search/metadata",
              body:["originalFileName":stem,"withDeleted":true,"size":1000,"page":page], retryPolicy:.safeRead))
            guard let assets = dto["assets"] as? [String:Any], let items = assets["items"] as? [[String:Any]] else {throw DeletionSafetyError.unsafeObservation}
            for item in items {
                guard let remoteOwner = item["ownerId"] as? String else {throw DeletionSafetyError.unsafeObservation}
                guard remoteOwner == owner else {continue}
                guard let name = item["originalFileName"] as? String else {throw DeletionSafetyError.unsafeObservation}
                guard URL(fileURLWithPath:name).deletingPathExtension().lastPathComponent.caseInsensitiveCompare(stem) == .orderedSame else {continue}
                guard let id = item["id"] as? String, UUID(uuidString:id) != nil,
                      let checksum = item["checksum"] as? String, let trashed = item["isTrashed"] as? Bool,
                      item.keys.contains("libraryId"), item["libraryId"] is NSNull || item["libraryId"] is String,
                      item["isExternal"] == nil || item["isExternal"] is Bool else {throw DeletionSafetyError.unsafeObservation}
                let hex = try Self.hexChecksum(checksum)
                if let previous = seen[id] {
                    guard previous == hex else {throw DeletionSafetyError.remoteMismatch}
                    continue
                }
                seen[id] = hex
                results.append(ForwardFilenameCandidate(id:id,checksum:hex,isTrashed:trashed,
                  isExternal:item["libraryId"] is String || item["isExternal"] as? Bool == true))
            }
            guard let nextValue = assets["nextPage"], !(nextValue is NSNull) else {return results}
            let next = (nextValue as? String).flatMap(Int.init) ?? (nextValue as? Int)
            guard next == page + 1 else {throw DeletionSafetyError.unsafeObservation}
            page += 1
        }
        throw DeletionSafetyError.diagnosticLimitExceeded
    }
    func restore(_ id: String) async throws {
        guard UUID(uuidString: id) != nil else { throw DeletionSafetyError.invalidTargets }
        _ = try await request("POST", "trash/restore/assets", body:["ids":[id]])
    }
}
