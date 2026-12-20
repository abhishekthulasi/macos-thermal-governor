import Darwin
import Dispatch
import Foundation
import GovernorCore
import os

private let macOSAdminGID: gid_t = 80
private let maxIpcRequestBytes = 256
private let maxIpcReplyBytes = 4_096
private let maxConcurrentIpcClients = 8

enum UnixIpcError: Error, Sendable, CustomStringConvertible {
    case pathTooLong(String)
    case insecureDirectory(String)
    case socketFailed(String)
    case connectFailed(socketPath: String, message: String)
    case ioFailed(String)

    var description: String {
        switch self {
        case .pathTooLong(let path):
            "IPC socket path exceeds sun_path limit: \(path)"
        case .insecureDirectory(let msg):
            "insecure IPC directory: \(msg)"
        case .socketFailed(let msg):
            "IPC socket error: \(msg)"
        case .connectFailed(let socketPath, let message):
            "failed to connect to \(socketPath): \(message)"
        case .ioFailed(let msg):
            "IPC I/O error: \(msg)"
        }
    }
}

final class UnixIpcServer: @unchecked Sendable {
    private struct ServerState {
        var stopped = false
        let source: DispatchSourceRead
    }

    private let socketPath: String
    private let state: OSAllocatedUnfairLock<ServerState>
    private let inFlight = OSAllocatedUnfairLock(initialState: 0)

    init(
        socketPath: String,
        dryRun: Bool,
        handler: @escaping @Sendable (IpcCommand) async -> String
    ) throws {
        self.socketPath = socketPath
        try Self.prepareDirectory(for: socketPath, dryRun: dryRun)

        let unlinkResult = Darwin.unlink(socketPath)
        if unlinkResult != 0 && errno != ENOENT {
            throw UnixIpcError.socketFailed("unlink failed: \(Self.posixError(errno))")
        }

        let listenFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFd >= 0 else {
            throw UnixIpcError.socketFailed("socket() failed: \(Self.posixError(errno))")
        }

        var closeOnFailure = true
        var unlinkOnFailure = false
        defer {
            if closeOnFailure { _ = Darwin.close(listenFd) }
            if unlinkOnFailure { _ = Darwin.unlink(socketPath) }
        }

        try Self.setCloexec(listenFd)
        try Self.setNonBlocking(listenFd, enabled: true)

        var addr = try Self.makeSockAddr(path: socketPath)
        let bindRc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRc == 0 else {
            throw UnixIpcError.socketFailed("bind(\(socketPath)) failed: \(Self.posixError(errno))")
        }
        unlinkOnFailure = true

        let sockMode: mode_t = dryRun ? 0o600 : 0o660
        guard Darwin.chmod(socketPath, sockMode) == 0 else {
            throw UnixIpcError.socketFailed("chmod(\(socketPath)) failed: \(Self.posixError(errno))")
        }
        if !dryRun && Darwin.geteuid() == 0 {
            _ = Darwin.chown(socketPath, uid_t.max, macOSAdminGID)
        }

        guard Darwin.listen(listenFd, 16) == 0 else {
            throw UnixIpcError.socketFailed("listen() failed: \(Self.posixError(errno))")
        }

        let acceptQueue = DispatchQueue(label: "com.local.macos-thermal-governor.ipc-accept", qos: .utility)
        let source = DispatchSource.makeReadSource(fileDescriptor: listenFd, queue: acceptQueue)
        self.state = OSAllocatedUnfairLock(initialState: ServerState(source: source))

        let inFlightRef = self.inFlight
        source.setEventHandler {
            while true {
                let clientFd = Darwin.accept(listenFd, nil, nil)
                if clientFd < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    DaemonLog.info("IPC accept error: \(Self.posixError(err))")
                    break
                }

                Self.handleAcceptedClient(
                    clientFd: clientFd,
                    inFlight: inFlightRef,
                    handler: handler
                )
            }
        }

        let pathToUnlink = socketPath
        source.setCancelHandler {
            _ = Darwin.close(listenFd)
            _ = Darwin.unlink(pathToUnlink)
        }

        closeOnFailure = false
        unlinkOnFailure = false
        source.resume()
    }

    func stop() {
        let sourceToCancel = state.withLock { s -> DispatchSourceRead? in
            if s.stopped { return nil }
            s.stopped = true
            return s.source
        }
        if let sourceToCancel {
            sourceToCancel.cancel()
        }
        _ = Darwin.unlink(socketPath)
    }

    private static func handleAcceptedClient(
        clientFd: Int32,
        inFlight: OSAllocatedUnfairLock<Int>,
        handler: @escaping @Sendable (IpcCommand) async -> String
    ) {
        let accepted = inFlight.withLock { count -> Bool in
            guard count < maxConcurrentIpcClients else { return false }
            count += 1
            return true
        }

        guard accepted else {
            _ = Self.setNoSigPipe(clientFd)
            _ = try? Self.writeAll(fd: clientFd, bytes: Array("err server busy\n".utf8))
            _ = Darwin.close(clientFd)
            return
        }

        DispatchQueue.global(qos: .utility).async {
            var shouldReleaseInThisBlock = true
            defer {
                if shouldReleaseInThisBlock {
                    _ = Darwin.close(clientFd)
                    inFlight.withLock { $0 -= 1 }
                }
            }

            do {
                try Self.setCloexec(clientFd)
                try Self.setNonBlocking(clientFd, enabled: false)
                _ = Self.setNoSigPipe(clientFd)
                Self.setSocketTimeouts(clientFd, readSec: 1, writeSec: 1)
            } catch {
                DaemonLog.info("IPC client socket setup failed: \(error)")
                return
            }

            let command: IpcCommand
            switch Self.readRequestLine(fd: clientFd, limit: maxIpcRequestBytes) {
            case .line(let raw):
                do {
                    command = try IpcCommand.parse(raw)
                } catch {
                    _ = try? Self.writeAll(fd: clientFd, bytes: Array("\(error)\n".utf8))
                    return
                }
            case .tooLarge:
                _ = try? Self.writeAll(fd: clientFd, bytes: Array("err request too large\n".utf8))
                return
            case .failed:
                return
            }

            shouldReleaseInThisBlock = false
            Task {
                let rawReply = await handler(command)
                let reply = rawReply.hasSuffix("\n") ? rawReply : rawReply + "\n"
                DispatchQueue.global(qos: .utility).async {
                    _ = try? Self.writeAll(fd: clientFd, bytes: Array(reply.utf8))
                    _ = Darwin.close(clientFd)
                    inFlight.withLock { $0 -= 1 }
                }
            }
        }
    }

    private enum ReadLineResult {
        case line(String)
        case tooLarge
        case failed
    }

    private static func readRequestLine(fd: Int32, limit: Int) -> ReadLineResult {
        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 64)

        while true {
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n > 0 {
                if let nlIdx = chunk[0..<n].firstIndex(of: 0x0A) {
                    buffer.append(contentsOf: chunk[0..<nlIdx])
                    break
                }
                buffer.append(contentsOf: chunk[0..<n])
                if buffer.count > limit {
                    return .tooLarge
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return .failed
            }
        }

        guard buffer.count <= limit else {
            return .tooLarge
        }
        guard let text = String(bytes: buffer, encoding: .utf8) else {
            return .failed
        }
        return .line(text)
    }

    private static func prepareDirectory(for socketPath: String, dryRun: Bool) throws {
        let parent = (socketPath as NSString).deletingLastPathComponent
        guard !parent.isEmpty else {
            throw UnixIpcError.insecureDirectory("empty parent directory for \(socketPath)")
        }

        do {
            try FileManager.default.createDirectory(
                atPath: parent,
                withIntermediateDirectories: true
            )
        } catch {
            throw UnixIpcError.socketFailed("failed to create \(parent): \(error)")
        }

        var st = Darwin.stat()
        guard Darwin.lstat(parent, &st) == 0 else {
            throw UnixIpcError.socketFailed("lstat(\(parent)) failed: \(posixError(errno))")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw UnixIpcError.insecureDirectory("\(parent) is not a real directory")
        }
        guard st.st_uid == Darwin.geteuid() else {
            throw UnixIpcError.insecureDirectory("\(parent) is not owned by uid \(Darwin.geteuid())")
        }

        let dirMode: mode_t = dryRun ? 0o700 : 0o750
        guard Darwin.chmod(parent, dirMode) == 0 else {
            throw UnixIpcError.socketFailed("chmod(\(parent)) failed: \(posixError(errno))")
        }
        if !dryRun && Darwin.geteuid() == 0 {
            _ = Darwin.chown(parent, uid_t.max, macOSAdminGID)
        }
    }

    fileprivate static func makeSockAddr(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard !utf8.isEmpty, utf8.count < maxLen else {
            throw UnixIpcError.pathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: utf8)
            raw[utf8.count] = 0
        }
        let sunPathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 2
        addr.sun_len = UInt8(min(sunPathOffset + utf8.count + 1, MemoryLayout<sockaddr_un>.size))
        return addr
    }

    fileprivate static func setCloexec(_ fd: Int32) throws {
        guard Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) >= 0 else {
            throw UnixIpcError.socketFailed("fcntl(F_SETFD) failed: \(posixError(errno))")
        }
    }

    fileprivate static func setNonBlocking(_ fd: Int32, enabled: Bool) throws {
        let flags = Darwin.fcntl(fd, F_GETFL)
        guard flags >= 0 else {
            throw UnixIpcError.socketFailed("fcntl(F_GETFL) failed: \(posixError(errno))")
        }
        let nextFlags = enabled ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK)
        guard Darwin.fcntl(fd, F_SETFL, nextFlags) >= 0 else {
            throw UnixIpcError.socketFailed("fcntl(F_SETFL) failed: \(posixError(errno))")
        }
    }

    fileprivate static func setNoSigPipe(_ fd: Int32) -> Int32 {
        var one: Int32 = 1
        return Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &one,
            socklen_t(MemoryLayout<Int32>.size)
        )
    }

    fileprivate static func setSocketTimeouts(_ fd: Int32, readSec: Int, writeSec: Int) {
        var readTv = timeval(tv_sec: readSec, tv_usec: 0)
        var writeTv = timeval(tv_sec: writeSec, tv_usec: 0)
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_RCVTIMEO,
            &readTv,
            socklen_t(MemoryLayout<timeval>.size)
        )
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_SNDTIMEO,
            &writeTv,
            socklen_t(MemoryLayout<timeval>.size)
        )
    }

    fileprivate static func writeAll(fd: Int32, bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw UnixIpcError.ioFailed("write failed: \(posixError(errno))")
                }
            }
        }
    }

    fileprivate static func posixError(_ code: Int32) -> String {
        String(cString: Darwin.strerror(code))
    }
}

enum UnixIpcClient {
    static func send(command: IpcCommand, socketPath: String) throws -> String {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixIpcError.socketFailed("socket() failed: \(UnixIpcServer.posixError(errno))")
        }
        defer { _ = Darwin.close(fd) }

        try UnixIpcServer.setCloexec(fd)
        _ = UnixIpcServer.setNoSigPipe(fd)
        // Allow up to 15s for replies when snooze/resume invokes pmset sequentially.
        UnixIpcServer.setSocketTimeouts(fd, readSec: 15, writeSec: 2)

        var addr = try UnixIpcServer.makeSockAddr(path: socketPath)
        while true {
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if rc == 0 { break }
            if errno == EINTR { continue }
            throw UnixIpcError.connectFailed(
                socketPath: socketPath,
                message: UnixIpcServer.posixError(errno)
            )
        }

        let wire = switch command {
        case .status: "status\n"
        case .resume: "resume\n"
        case .snooze(let seconds): "snooze \(seconds)\n"
        }

        try UnixIpcServer.writeAll(fd: fd, bytes: Array(wire.utf8))
        _ = Darwin.shutdown(fd, SHUT_WR)

        var replyBytes = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 256)
        while true {
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n > 0 {
                let remaining = maxIpcReplyBytes - replyBytes.count
                if remaining > 0 {
                    replyBytes.append(contentsOf: chunk[0..<min(n, remaining)])
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw UnixIpcError.ioFailed("read failed: \(UnixIpcServer.posixError(errno))")
            }
        }

        return String(bytes: replyBytes, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}