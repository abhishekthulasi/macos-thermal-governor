import Darwin
import Dispatch
import Foundation
import GovernorCore
import os

private let pmsetExecutablePath = "/usr/bin/pmset"
private let maxPmsetOutputBytes = 256 * 1024

enum PmsetError: Error, Sendable, CustomStringConvertible {
    case launchFailed(String)
    case timedOut
    case nonZeroExit(reason: String, stderr: String)
    case invalidUtf8
    case parseFailed(PmsetParseError)

    var description: String {
        switch self {
        case .launchFailed(let msg):
            "failed to launch pmset: \(msg)"
        case .timedOut:
            "pmset timed out"
        case .nonZeroExit(let reason, let stderr):
            stderr.isEmpty ? "pmset failed (\(reason))" : "pmset failed (\(reason)): \(stderr)"
        case .invalidUtf8:
            "pmset output was not valid UTF-8"
        case .parseFailed(let err):
            "failed to parse pmset output: \(err)"
        }
    }
}

struct PmsetAdapter: Sendable {
    let dryRun: Bool
    let timeoutSeconds: TimeInterval

    init(dryRun: Bool, timeoutSeconds: TimeInterval = 5.0) {
        self.dryRun = dryRun
        self.timeoutSeconds = timeoutSeconds
    }

    func queryCustom() async throws -> PmsetSnapshot {
        let result = try await runPmset(arguments: ["-g", "custom"])
        guard let output = String(data: result.stdout, encoding: .utf8) else {
            throw PmsetError.invalidUtf8
        }
        do {
            return try PmsetParser.parseCustomOutput(output)
        } catch {
            throw PmsetError.parseFailed(error)
        }
    }

    /// Applies power mode changes synchronously per targeted profile. Returns `true` if all succeeded.
    func setLpm(
        profiles: PowerProfileMask,
        enable: Bool,
        keys: [PowerProfileMask: PmsetPowerKey]
    ) async -> Bool {
        guard !profiles.isEmpty else { return true }

        let val = enable ? "1" : "0"
        let targets: [(PowerProfileMask, String)] = [
            (.battery, "-b"),
            (.ac, "-c"),
        ]

        var allOk = true
        for (profile, flag) in targets where profiles.contains(profile) {
            let key = (keys[profile] ?? .lowPowerMode).rawValue
            if dryRun {
                DaemonLog.info("[dry-run] would run: \(pmsetExecutablePath) \(flag) \(key) \(val)")
                continue
            }

            do {
                _ = try await runPmset(arguments: [flag, key, val])
                DaemonLog.info("pmset \(flag) \(key) \(val)")
            } catch {
                DaemonLog.info("pmset \(flag) \(key) \(val) failed: \(error)")
                allOk = false
            }
        }
        return allOk
    }

    private struct ExecState {
        var finished = false
        var timedOut = false
    }

    private struct PmsetResult: Sendable {
        let stdout: Data
        let stderr: Data
    }

    private func runPmset(arguments: [String]) async throws -> PmsetResult {
        let timeout = timeoutSeconds
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let outPipe = Pipe()
                let errPipe = Pipe()

                process.executableURL = URL(fileURLWithPath: pmsetExecutablePath)
                process.arguments = arguments
                process.environment = [:]
                process.standardOutput = outPipe
                process.standardError = errPipe
                process.standardInput = FileHandle.nullDevice

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: PmsetError.launchFailed("\(error)"))
                    return
                }

                // Close parent write ends so readers observe EOF as soon as pmset exits.
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()

                let pid = process.processIdentifier
                let execState = OSAllocatedUnfairLock(initialState: ExecState())
                let timeoutWork = DispatchWorkItem {
                    let shouldKill = execState.withLock { state -> Bool in
                        if state.finished { return false }
                        state.timedOut = true
                        return true
                    }
                    if shouldKill {
                        _ = Darwin.kill(pid, SIGTERM)
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeout,
                    execute: timeoutWork
                )

                let outFd = outPipe.fileHandleForReading.fileDescriptor
                let errFd = errPipe.fileHandleForReading.fileDescriptor
                let outBox = OSAllocatedUnfairLock(initialState: Data())
                let errBox = OSAllocatedUnfairLock(initialState: Data())

                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = Self.readAllCapped(fd: outFd, limit: maxPmsetOutputBytes)
                    outBox.withLock { $0 = data }
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    let data = Self.readAllCapped(fd: errFd, limit: maxPmsetOutputBytes)
                    errBox.withLock { $0 = data }
                    group.leave()
                }

                group.wait()
                process.waitUntilExit()
                execState.withLock { $0.finished = true }
                timeoutWork.cancel()

                try? outPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForReading.close()

                if execState.withLock({ $0.timedOut }) {
                    continuation.resume(throwing: PmsetError.timedOut)
                    return
                }

                let stdout = outBox.withLock { $0 }
                let stderr = errBox.withLock { $0 }

                guard process.terminationReason == .exit && process.terminationStatus == 0 else {
                    let reason = process.terminationReason == .exit
                        ? "exit \(process.terminationStatus)"
                        : "signal \(process.terminationStatus)"
                    let errText = String(data: stderr, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    continuation.resume(throwing: PmsetError.nonZeroExit(reason: reason, stderr: errText))
                    return
                }

                continuation.resume(returning: PmsetResult(stdout: stdout, stderr: stderr))
            }
        }
    }

    private static func readAllCapped(fd: Int32, limit: Int) -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let n = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, raw.count)
            }
            if n > 0 {
                let remaining = limit - data.count
                if remaining > 0 {
                    data.append(contentsOf: chunk[0..<min(n, remaining)])
                }
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
        return data
    }
}