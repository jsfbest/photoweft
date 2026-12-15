import Foundation
import Darwin

/// Acquire BEFORE constructing a live safety controller: its startup intentionally disarms
/// deletion. A second app must not run that startup against the first app's state file.
final class ImmiBridgeInstanceLease {
    private let fd: Int32
    init(directory: URL) throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let file = directory.appendingPathComponent("runtime-owner.lock")
        let descriptor = open(file.path,O_CREAT | O_RDWR | O_NOFOLLOW,0o600)
        guard descriptor >= 0 else { throw ImmiBridgeControlError.unsafePath }
        var info = stat()
        guard fstat(descriptor,&info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0 else { close(descriptor);throw ImmiBridgeControlError.unsafePath }
        guard flock(descriptor,LOCK_EX | LOCK_NB) == 0 else { close(descriptor);throw ImmiBridgeControlError.transport(EADDRINUSE) }
        _ = fcntl(descriptor,F_SETFD,FD_CLOEXEC)
        fd = descriptor
    }
    deinit { close(fd) }
}
