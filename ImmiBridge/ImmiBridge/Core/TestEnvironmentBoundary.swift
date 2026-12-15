import Foundation

/// Build-time environment boundary. Test builds stay loopback-only; production builds
/// allow formal HTTPS or trusted private-LAN endpoints. Read-only production builds
/// additionally enforce an HTTP method/path allowlist.
enum TestEnvironmentBoundary {
    static let ports = 32400...32499
    #if IMMIBRIDGE_READ_ONLY
    static let productionReadOnly = true
    static let productionFullAccess = false
    #elseif IMMIBRIDGE_FORMAL
    static let productionReadOnly = false
    static let productionFullAccess = true
    #else
    static let productionReadOnly = false
    static let productionFullAccess = false
    #endif
    static let productionAccess = productionReadOnly || productionFullAccess

    static var buildNotice: String {
        if productionReadOnly { return "正式只读接入 · 上传、删除、恢复已锁定" }
        if productionFullAccess { return "正式接入 · 删除与恢复可用，Mac 上传默认关闭" }
        return "隔离测试版本 · 正式环境仍锁定"
    }

    static func permitsConnection(_ url: URL, mockedTransport: Bool = false) -> Bool {
        if !productionAccess { return permits(url, mockedTransport:mockedTransport) }
        if mockedTransport, let host = URLComponents(url:url,resolvingAgainstBaseURL:false)?.host?.lowercased(),
           host.hasSuffix(".invalid") { return true }
        guard let c = URLComponents(url:url,resolvingAgainstBaseURL:false), let host = c.host?.lowercased(),
              !host.isEmpty, c.user == nil, c.password == nil, c.query == nil, c.fragment == nil else { return false }
        if c.scheme?.lowercased() == "https" { return true }
        guard c.scheme?.lowercased() == "http" else { return false }
        if ["localhost","127.0.0.1","::1","[::1]"].contains(host) { return true }
        let parts = host.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count == 4 else {return false}
        let octets = parts.compactMap {Int($0)}
        guard octets.count == 4, zip(parts,octets).allSatisfy({String($0.1) == $0.0}) else {return false}
        return octets.count == 4 && octets.allSatisfy {(0...255).contains($0)} &&
          (octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1])) || (octets[0] == 192 && octets[1] == 168))
    }

    static func requireWritesAllowed() throws {
        guard !productionReadOnly else { throw DeletionSafetyError.productionReadOnly }
    }

    static func requireReadEndpoint(_ url: URL, session: URLSession) throws {
        guard permitsConnection(url,mockedTransport:usesMockTransport(session)) else { throw DeletionSafetyError.testEnvironmentOnly }
    }

    static func requireRequest(_ method:String, path:String, base:URL, session:URLSession) throws {
        try requireReadEndpoint(base,session:session)
        guard productionReadOnly else { return }
        let getPaths: Set<String> = ["server/ping","server/version","users/me","server/features","server/config","assets/statistics"]
        let assetID = path.hasPrefix("assets/") ? String(path.dropFirst(7)):""
        guard (method == "GET" && (getPaths.contains(path) || UUID(uuidString:assetID) != nil)) ||
              (method == "POST" && ["assets/bulk-upload-check","auth/login"].contains(path)) else { throw DeletionSafetyError.productionReadOnly }
    }

    static func photosReadsAllowed(_ user:String = NSUserName()) -> Bool {
        productionAccess || dedicatedPhotosUser(user)
    }

    static func permits(_ url: URL, mockedTransport: Bool = false) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return false }
        if mockedTransport && host.hasSuffix(".invalid") { return true }
        return ["127.0.0.1", "::1", "[::1]", "localhost"].contains(host) && ports.contains(components.port ?? 0)
    }

    static func usesMockTransport(_ session: URLSession) -> Bool {
        usesMockTransport(session.configuration)
    }

    static func usesMockTransport(_ configuration: URLSessionConfiguration) -> Bool {
        let defaults = Set((URLSessionConfiguration.ephemeral.protocolClasses ?? []).map(ObjectIdentifier.init))
        return (configuration.protocolClasses ?? []).contains { !defaults.contains(ObjectIdentifier($0)) }
    }

    static func requireEndpoint(_ url: URL, session: URLSession) throws {
        try requireWritesAllowed()
        guard permitsConnection(url, mockedTransport: usesMockTransport(session)) else { throw DeletionSafetyError.testEnvironmentOnly }
    }

    static func dedicatedPhotosUser(_ user: String = NSUserName()) -> Bool { user == "immibridge-test" }

    static func requirePhotosAccount() throws {
        guard photosReadsAllowed() else { throw DeletionSafetyError.testEnvironmentOnly }
    }
}
