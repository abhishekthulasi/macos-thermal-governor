import Darwin
import Foundation
import GovernorCore

struct StateStore: Sendable {
    let path: String
    let dryRun: Bool

    func load() -> PowerProfileMask {
        guard !dryRun else { return .none }

        guard let content = Self.readRegularFileIfPresent(path: path) else {
            return .none
        }

        let uptime = Self.currentUptimeSeconds()
        switch StateCodec.decode(content, currentUptimeSeconds: uptime) {
        case .valid(let owned):
            return owned
        case .staleReboot:
            DaemonLog.info("Discarding stale state file from a previous boot: \(path)")
            _ = Darwin.unlink(path)
            return .none
        case .corrupt(let reason):
            DaemonLog.info("Discarding corrupt state file (\(reason)): \(path)")
            _ = Darwin.unlink(path)
            return .none
        }
    }

    func save(owned: PowerProfileMask) {
        guard !dryRun else { return }

        if owned.isEmpty {
            let rc = Darwin.unlink(path)
            if rc != 0 && errno != ENOENT {
                DaemonLog.info("Failed to remove state file \(path): \(Self.posixError(errno))")
            }
            return
        }

        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            do {
                try FileManager.default.createDirectory(
                    atPath: parent,
                    withIntermediateDirectories: true
                )
            } catch {
                DaemonLog.info("Failed to create state directory \(parent): \(error)")
                return
            }
        }

        let payload = StateCodec.encode(owned: owned, uptimeSeconds: Self.currentUptimeSeconds())
        let bytes = Array(payload.utf8)
        let tmpPath = "\(path).tmp.\(Darwin.getpid())"

        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            DaemonLog.info("Failed to open temp state file \(tmpPath): \(Self.posixError(errno))")
            return
        }

        var needsClose = true
        do {
            try Self.writeAll(fd: fd, bytes: bytes)
            guard Darwin.fsync(fd) == 0 else {
                throw StateStoreError.io("fsync failed: \(Self.posixError(errno))")
            }
            needsClose = false
            guard Darwin.close(fd) == 0 else {
                throw StateStoreError.io("close failed: \(Self.posixError(errno))")
            }
            guard Darwin.rename(tmpPath, path) == 0 else {
                throw StateStoreError.io("rename failed: \(Self.posixError(errno))")
            }
        } catch StateStoreError.io(let message) {
            DaemonLog.info("Failed to persist state file \(path): \(message)")
            if needsClose { _ = Darwin.close(fd) }
            _ = Darwin.unlink(tmpPath)
        } catch {
            DaemonLog.info("Failed to persist state file \(path): \(error)")
            if needsClose { _ = Darwin.close(fd) }
            _ = Darwin.unlink(tmpPath)
        }
    }

    private enum StateStoreError: Error {
        case io(String)
    }

    private static func currentUptimeSeconds() -> UInt64 {
        let raw = floor(ProcessInfo.processInfo.systemUptime)
        return raw > 0 ? UInt64(raw) : 0
    }

    private static func readRegularFileIfPresent(path: String) -> String? {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let err = errno
            if err != ENOENT {
                DaemonLog.info("Failed to open state file \(path): \(posixError(err))")
            }
            return nil
        }
        defer { _ = Darwin.close(fd) }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            DaemonLog.info("Ignoring non-regular state file: \(path)")
            return nil
        }

        let maxBytes = 4_096
        guard st.st_size <= maxBytes else {
            DaemonLog.info("Discarding oversized state file: \(path)")
            _ = Darwin.unlink(path)
            return nil
        }

        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 512)
        while true {
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                if buffer.count > maxBytes {
                    DaemonLog.info("Discarding oversized state file: \(path)")
                    _ = Darwin.unlink(path)
                    return nil
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                DaemonLog.info("Failed to read state file \(path): \(posixError(errno))")
                return nil
            }
        }

        guard let text = String(bytes: buffer, encoding: .utf8) else {
            DaemonLog.info("Discarding non-UTF-8 state file: \(path)")
            _ = Darwin.unlink(path)
            return nil
        }
        return text
    }

    private static func writeAll(fd: Int32, bytes: [UInt8]) throws(StateStoreError) {
        let failedErrno: Int32 = bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return n < 0 ? errno : EIO
                }
            }
            return 0
        }
        if failedErrno != 0 {
            throw StateStoreError.io("write failed: \(posixError(failedErrno))")
        }
    }

    private static func posixError(_ code: Int32) -> String {
        String(cString: Darwin.strerror(code))
    }
}