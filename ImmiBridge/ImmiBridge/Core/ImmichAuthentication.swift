import Foundation

enum ImmichAuthenticationError: Error, LocalizedError {
    case rejected, invalidSession, unavailable(Int)
    var errorDescription: String? {
        switch self {
        case .rejected: return "Immich 拒绝了登录信息。请确认邮箱和密码；网页登录状态不会自动用于 App。若服务只允许 OAuth，请改用 API Key。"
        case .invalidSession: return "登录会话无效或已过期，请重新登录。"
        case .unavailable(let status): return "Immich 登录未成功（HTTP \(status)），未保存密码或更改照片。"
        }
    }
}

/// A versioned Keychain representation keeps existing API keys compatible while
/// distinguishing session tokens. Passwords are never part of the stored value.
enum ImmichAuthentication {
    private static let sessionPrefix = "immibridge-session-v1:"
    static func isSession(_ credential:String) -> Bool {credential.hasPrefix(sessionPrefix)}
    static func sessionCredential(_ token:String) -> String {sessionPrefix + Data(token.utf8).base64EncodedString()}
    static func apply(_ credential:String, to request:inout URLRequest) throws {
        request.setValue(nil,forHTTPHeaderField:"Authorization")
        request.setValue(nil,forHTTPHeaderField:"x-api-key")
        if isSession(credential) {
            guard let data = Data(base64Encoded:String(credential.dropFirst(sessionPrefix.count))),
                  let token = String(data:data,encoding:.utf8), !token.isEmpty,
                  !token.unicodeScalars.contains(where: {$0.value == 10 || $0.value == 13}) else {throw ImmichAuthenticationError.invalidSession}
            request.setValue("Bearer " + token,forHTTPHeaderField:"Authorization")
        } else {
            guard !credential.isEmpty, !credential.unicodeScalars.contains(where: {$0.value == 10 || $0.value == 13}) else {throw ImmichAuthenticationError.rejected}
            request.setValue(credential,forHTTPHeaderField:"x-api-key")
        }
    }

    static func signIn(server:URL,email:String,password:String,configuration:URLSessionConfiguration = .ephemeral) async throws -> String {
        guard !email.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, !password.isEmpty else {throw ImmichAuthenticationError.rejected}
        let base = server.lastPathComponent == "api" ? server:server.appendingPathComponent("api")
        configuration.httpShouldSetCookies = false;configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20;configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration:configuration,delegate:ForwardNoRedirectDelegate(),delegateQueue:nil)
        defer {session.invalidateAndCancel()}
        try TestEnvironmentBoundary.requireRequest("POST",path:"auth/login",base:base,session:session)
        var request = URLRequest(url:base.appendingPathComponent("auth/login"))
        request.httpMethod = "POST";request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject:["email":email.trimmingCharacters(in:.whitespacesAndNewlines),"password":password])
        let (data,response) = try await session.data(for:request)
        guard let response = response as? HTTPURLResponse else {throw ImmichAuthenticationError.invalidSession}
        if response.statusCode == 401 || response.statusCode == 403 {throw ImmichAuthenticationError.rejected}
        guard (200..<300).contains(response.statusCode) else {throw ImmichAuthenticationError.unavailable(response.statusCode)}
        guard let object = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let token = object["accessToken"] as? String, !token.isEmpty else {throw ImmichAuthenticationError.invalidSession}
        let credential = sessionCredential(token)
        try TestEnvironmentBoundary.requireRequest("GET",path:"users/me",base:base,session:session)
        var me = URLRequest(url:base.appendingPathComponent("users/me"));try apply(credential,to:&me)
        let (meData,meResponse) = try await session.data(for:me)
        guard let meResponse = meResponse as? HTTPURLResponse, (200..<300).contains(meResponse.statusCode),
              let owner = try JSONSerialization.jsonObject(with:meData) as? [String:Any],
              let ownerID = owner["id"] as? String, !ownerID.isEmpty else {throw ImmichAuthenticationError.invalidSession}
        return credential
    }
}
