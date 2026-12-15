import Foundation
import Darwin

private enum LocalControlWire {
    static let maximumBytes = 16 * 1024 * 1024

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ImmiBridgeControlError.unsafePath }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func configure(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var enabled: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    static func verifyPeer(_ fd: Int32) throws {
        var uid: uid_t = 0; var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw ImmiBridgeControlError.unsafePath }
    }

    static func verifyFile(_ url: URL, type: mode_t) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == type, info.st_mode & 0o077 == 0 else { throw ImmiBridgeControlError.unsafePath }
    }

    static func readFrame(_ fd: Int32) throws -> Data {
        var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maximumBytes {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { throw ImmiBridgeControlError.timeout }
                throw ImmiBridgeControlError.transport(errno)
            }
            guard count > 0 else { throw ImmiBridgeControlError.transport(ECONNRESET) }
            data.append(buffer, count: count)
            guard data.count <= maximumBytes else { throw ImmiBridgeControlError.protocolMismatch }
            if let newline = data.firstIndex(of: 10) {
                guard data[data.index(after: newline)...].allSatisfy({ $0 == 10 || $0 == 13 || $0 == 32 }) else { throw ImmiBridgeControlError.protocolMismatch }
                return data[..<newline]
            }
        }
        throw ImmiBridgeControlError.protocolMismatch
    }

    static func writeFrame<T: Encodable>(_ value: T, _ fd: Int32) throws {
        var data = try JSONEncoder().encode(value)
        guard data.count <= maximumBytes else { throw ImmiBridgeControlError.protocolMismatch }
        data.append(10)
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ImmiBridgeControlError.transport(errno) }
                offset += count
            }
        }
    }
}

/// The CLI only talks to the running GUI. It never opens the safety DB or Keychain.
public enum ImmiBridgeLocalClient {
    public static func defaultEndpointFiles() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let identifiers = [ImmiBridgeApplicationIdentity.defaultBundleIdentifier,ImmiBridgeApplicationIdentity.defaultIsolatedBundleIdentifier] + ImmiBridgeApplicationIdentity.legacyBundleIdentifiers
        return identifiers.compactMap {try? ImmiBridgeApplicationIdentity.endpointFile(bundleIdentifier:$0,home:home)} +
          [home.appendingPathComponent("Library/Application Support/ImmiBridgeSafety/control-endpoint.json")]
    }

    static func resolveEndpointFile(_ candidates: [URL]) throws -> URL {
        var live: [URL] = []
        for file in candidates where FileManager.default.fileExists(atPath:file.path) {
            try LocalControlWire.verifyFile(file,type:S_IFREG)
            let endpoint = try JSONDecoder().decode(ImmiBridgeControlEndpoint.self,from:Data(contentsOf:file))
            guard endpoint.version == 1 else {throw ImmiBridgeControlError.protocolMismatch}
            guard endpoint.pid > 0, kill(endpoint.pid,0) == 0, FileManager.default.fileExists(atPath:endpoint.socketPath) else {continue}
            try LocalControlWire.verifyFile(URL(fileURLWithPath:endpoint.socketPath),type:S_IFSOCK)
            if !live.contains(file) {live.append(file)}
        }
        guard !live.isEmpty else {throw ImmiBridgeControlError.appNotRunning}
        guard live.count == 1 else {throw ImmiBridgeControlError.invalidArguments("检测到多个运行实例，请用 --bundle-id 或 --endpoint-file 明确选择。")}
        return live[0]
    }

    public static func send(_ input: ImmiBridgeControlRequest, endpointFile: URL? = nil) throws -> ImmiBridgeControlResponse {
        let candidates = endpointFile.map { [$0] } ?? defaultEndpointFiles()
        let file = try resolveEndpointFile(candidates)
        try LocalControlWire.verifyFile(file, type: S_IFREG)
        let endpoint = try JSONDecoder().decode(ImmiBridgeControlEndpoint.self, from: Data(contentsOf: file))
        guard endpoint.version == 1 else { throw ImmiBridgeControlError.protocolMismatch }
        guard FileManager.default.fileExists(atPath:endpoint.socketPath) else { throw ImmiBridgeControlError.appNotRunning }
        try LocalControlWire.verifyFile(URL(fileURLWithPath: endpoint.socketPath), type: S_IFSOCK)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ImmiBridgeControlError.transport(errno) }
        defer { close(fd) }; LocalControlWire.configure(fd)
        var address = try LocalControlWire.address(endpoint.socketPath)
        let connected = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw ImmiBridgeControlError.appNotRunning }
        try LocalControlWire.verifyPeer(fd)
        var request = input; request.session = endpoint.session
        try LocalControlWire.writeFrame(request, fd)
        let response = try JSONDecoder().decode(ImmiBridgeControlResponse.self, from: LocalControlWire.readFrame(fd))
        guard response.version == 1, response.requestID == request.id else { throw ImmiBridgeControlError.protocolMismatch }
        return response
    }
}

/// Private per-user AF_UNIX channel: no TCP listener, no HTTP endpoint, no credentials.
public final class ImmiBridgeLocalServer: @unchecked Sendable {
    private let socketURL: URL
    private let endpointURL: URL
    private let handler: @Sendable (ImmiBridgeControlRequest) async -> ImmiBridgeControlResponse
    private let queue = DispatchQueue(label: "immibridge.local-control")
    private let connections = DispatchSemaphore(value: 8)
    private let lock = NSLock()
    private var listener: Int32 = -1
    private var lease: Int32 = -1
    private var source: DispatchSourceRead?
    private var published = false
    private let session = UUID().uuidString

    public init(socketURL: URL, endpointFile: URL, handler: @escaping @Sendable (ImmiBridgeControlRequest) async -> ImmiBridgeControlResponse) {
        self.socketURL = socketURL; self.endpointURL = endpointFile; self.handler = handler
    }

    public func start() throws {
        lock.lock(); defer { lock.unlock() }
        guard listener < 0 else { return }
        let parent = endpointURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
        try LocalControlWire.verifyFile(parent, type: S_IFDIR)
        let leaseFD = open(endpointURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard leaseFD >= 0 else { throw ImmiBridgeControlError.unsafePath }
        guard flock(leaseFD, LOCK_EX | LOCK_NB) == 0 else { close(leaseFD); throw ImmiBridgeControlError.transport(EADDRINUSE) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { close(leaseFD); throw ImmiBridgeControlError.transport(errno) }
        var ownsSocket = false
        do {
            if FileManager.default.fileExists(atPath:endpointURL.path) {
                try LocalControlWire.verifyFile(endpointURL,type:S_IFREG)
                let info = try FileManager.default.attributesOfItem(atPath:endpointURL.path)
                guard ((info[.size] as? NSNumber)?.intValue ?? Int.max) <= 16384,
                      let old = try? JSONDecoder().decode(ImmiBridgeControlEndpoint.self,from:Data(contentsOf:endpointURL)),
                      old.version == 1, UUID(uuidString:old.session) != nil else { throw ImmiBridgeControlError.unsafePath }
            }
            LocalControlWire.configure(fd)
            if FileManager.default.fileExists(atPath: socketURL.path) {
                try LocalControlWire.verifyFile(socketURL, type: S_IFSOCK)
                let probe = socket(AF_UNIX, SOCK_STREAM, 0)
                guard probe >= 0 else { throw ImmiBridgeControlError.transport(errno) }
                var existing = try LocalControlWire.address(socketURL.path)
                let live = withUnsafePointer(to:&existing) { ptr in
                    ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { Darwin.connect(probe,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) }
                }
                let connectError = errno; close(probe)
                guard live != 0 else { throw ImmiBridgeControlError.transport(EADDRINUSE) }
                guard connectError == ECONNREFUSED || connectError == ENOENT else { throw ImmiBridgeControlError.transport(connectError) }
                try FileManager.default.removeItem(at: socketURL)
            }
            var address = try LocalControlWire.address(socketURL.path)
            let bound = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            guard bound == 0 else { throw ImmiBridgeControlError.transport(errno) }
            ownsSocket = true
            guard chmod(socketURL.path, 0o600) == 0, listen(fd, 8) == 0 else { throw ImmiBridgeControlError.transport(errno) }
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            let endpoint = ImmiBridgeControlEndpoint(version:1, pid:getpid(), socketPath:socketURL.path, session:session)
            try JSONEncoder().encode(endpoint).write(to:endpointURL, options:.atomic)
            try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:endpointURL.path)
            listener = fd; lease = leaseFD; published = true
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptAvailable() }
            source.setCancelHandler { close(fd) }
            self.source = source; source.resume()
        } catch {
            close(fd); close(leaseFD)
            if ownsSocket { try? FileManager.default.removeItem(at: socketURL) }
            throw error
        }
    }

    private func acceptAvailable() {
        lock.lock(); defer { lock.unlock() }
        let fd = listener
        guard fd >= 0 else { return }
        for _ in 0..<16 {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            guard connections.wait(timeout:.now()) == .success else { close(client); continue }
            let handler = self.handler; let session = self.session; let slots = connections
            Task.detached {
                defer { close(client); slots.signal() }
                LocalControlWire.configure(client)
                do {
                    try LocalControlWire.verifyPeer(client)
                    let request = try JSONDecoder().decode(ImmiBridgeControlRequest.self, from: LocalControlWire.readFrame(client))
                    guard request.version == 1, request.session == session else {
                        try LocalControlWire.writeFrame(ImmiBridgeControlResponse(requestID:request.id,ok:false,code:"protocol_mismatch",message:"控制协议或实例标识不匹配。"),client)
                        return
                    }
                    try LocalControlWire.writeFrame(await handler(request), client)
                } catch {
                    // Malformed/foreign clients never reach the GUI dispatcher.
                }
            }
        }
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        let hadSource = source != nil
        source?.cancel(); source = nil
        if listener >= 0 { if !hadSource { close(listener) }; listener = -1 }
        if published {
            try? FileManager.default.removeItem(at: socketURL)
            try? FileManager.default.removeItem(at: endpointURL)
            published = false
        }
        if lease >= 0 { close(lease); lease = -1 }
    }

    deinit { stop() }
}
