import Darwin
import Dispatch
import Foundation
import GovernorCore
import os

private let defaultDebounceSec: UInt64 = 45
private let defaultCooldownSec: UInt64 = 120
private let maxConfigDurationSec: UInt64 = 86_400
private let defaultSocketPath = "/var/run/macos-thermal-governor/control.sock"
private let defaultStatePath = "/var/run/macos-thermal-governor/state"

enum DaemonLog {
    static func info(_ message: String) {
        let line = "[\(Date.now.formatted(.iso8601))] \(message)\n"
        _ = line.withCString { Darwin.fputs($0, Darwin.stderr) }
        Darwin.fflush(Darwin.stderr)
    }
}

private enum ParsedCLI {
    case help
    case daemon(RuntimeConfig)
    case client(command: IpcCommand, socketPath: String)
}

private enum CLIError: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let msg): msg
        }
    }
}

private let usageText = """
Usage:
  macos-thermal-governor [--dry-run] [--debounce-sec N] [--cooldown-sec N] [--socket PATH] [--state-file PATH]
  macos-thermal-governor status [--socket PATH]
  macos-thermal-governor snooze [SECS] [--socket PATH]
  macos-thermal-governor resume [--socket PATH]
"""

@main
enum GovernorCLI {
    static func main() {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)

        let parsed: ParsedCLI
        do {
            parsed = try parseArgs(Array(CommandLine.arguments.dropFirst()))
        } catch {
            let line = "\(error)\n\(usageText)\n"
            _ = line.withCString { Darwin.fputs($0, Darwin.stderr) }
            Darwin.exit(2)
        }

        switch parsed {
        case .help:
            print(usageText)
            Darwin.exit(0)

        case .client(let command, let socketPath):
            runClient(command: command, socketPath: socketPath)

        case .daemon(let config):
            do {
                try runDaemon(config: config)
            } catch {
                DaemonLog.info("Fatal error: \(error)")
                Darwin.exit(1)
            }
        }
    }

    private static func runClient(command: IpcCommand, socketPath: String) {
        do {
            let reply = try UnixIpcClient.send(command: command, socketPath: socketPath)
            if reply.hasPrefix("err ") {
                let line = "\(reply)\n"
                _ = line.withCString { Darwin.fputs($0, Darwin.stderr) }
                Darwin.exit(1)
            }
            print(reply)
            Darwin.exit(0)
        } catch {
            var message = "\(error)"
            if socketPath == defaultSocketPath {
                message += " (if testing in --dry-run, pass --socket /tmp/macos-thermal-governor-dryrun-\(Darwin.geteuid())/control.sock)"
            }
            let line = "Error: \(message)\n"
            _ = line.withCString { Darwin.fputs($0, Darwin.stderr) }
            Darwin.exit(1)
        }
    }

    private static func runDaemon(config: RuntimeConfig) throws {
        guard config.dryRun || Darwin.geteuid() == 0 else {
            throw CLIError.message(
                "Must run as root (or pass --dry-run to observe without mutating pmset)"
            )
        }

        // Ignore termination signals so DispatchSource catches them cleanly without async-signal hazards.
        _ = Darwin.signal(SIGTERM, SIG_IGN)
        _ = Darwin.signal(SIGINT, SIG_IGN)

        let runtime = GovernorRuntime(config: config)
        let server = try UnixIpcServer(
            socketPath: config.socketPath,
            dryRun: config.dryRun
        ) { command in
            await runtime.handleIpc(command)
        }

        // Register ProcessInfo observers BEFORE reading initial thermal state to avoid missed edges.
        let thermalToken = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            let level = ThermalLevel(rawThermalState: ProcessInfo.processInfo.thermalState.rawValue)
            Task { await runtime.enqueueThermalChanged(level) }
        }

        let powerToken = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: nil
        ) { _ in
            Task { await runtime.enqueueExternalLpmChanged() }
        }

        let initialLevel = ThermalLevel(rawThermalState: ProcessInfo.processInfo.thermalState.rawValue)

        let signalQueue = DispatchQueue(label: "com.local.macos-thermal-governor.signals")
        let shutdownStarted = OSAllocatedUnfairLock(initialState: false)
        let handleSignal: @Sendable (Int32) -> Void = { sig in
            let first = shutdownStarted.withLock { started -> Bool in
                if started { return false }
                started = true
                return true
            }
            guard first else { return }

            DaemonLog.info("Received signal \(sig); shutting down cleanly...")
            Task {
                server.stop()
                await runtime.shutdown()
                DispatchQueue.main.async {
                    CFRunLoopStop(CFRunLoopGetMain())
                }
            }
        }

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        termSource.setEventHandler { handleSignal(SIGTERM) }
        termSource.resume()

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        intSource.setEventHandler { handleSignal(SIGINT) }
        intSource.resume()

        Task {
            await runtime.start(initialLevel: initialLevel)
        }

        withExtendedLifetime((thermalToken, powerToken, termSource, intSource, server)) {
            CFRunLoopRun()
        }

        termSource.cancel()
        intSource.cancel()
        NotificationCenter.default.removeObserver(thermalToken)
        NotificationCenter.default.removeObserver(powerToken)
        DaemonLog.info("Terminated cleanly.")
    }

    private static func parseArgs(_ args: [String]) throws -> ParsedCLI {
        var dryRun = false
        var debounceSec: UInt64?
        var cooldownSec: UInt64?
        var socketPath: String?
        var statePath: String?
        var positionals: [String] = []

        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "-h", "--help":
                return .help
            case "--dry-run":
                dryRun = true
            case "--debounce-sec":
                idx += 1
                guard idx < args.count else {
                    throw CLIError.message("Missing value for --debounce-sec")
                }
                debounceSec = try parseBoundedSeconds(args[idx], flag: "--debounce-sec")
            case "--cooldown-sec":
                idx += 1
                guard idx < args.count else {
                    throw CLIError.message("Missing value for --cooldown-sec")
                }
                cooldownSec = try parseBoundedSeconds(args[idx], flag: "--cooldown-sec")
            case "--socket":
                idx += 1
                guard idx < args.count, !args[idx].isEmpty else {
                    throw CLIError.message("Missing value for --socket")
                }
                socketPath = args[idx]
            case "--state-file":
                idx += 1
                guard idx < args.count, !args[idx].isEmpty else {
                    throw CLIError.message("Missing value for --state-file")
                }
                statePath = args[idx]
            default:
                if arg.hasPrefix("-") && positionals.first != "snooze" {
                    throw CLIError.message("Unknown option: \(arg)")
                }
                positionals.append(arg)
            }
            idx += 1
        }

        if !positionals.isEmpty {
            if dryRun || debounceSec != nil || cooldownSec != nil || statePath != nil {
                throw CLIError.message("Daemon flags cannot be combined with client subcommands")
            }
            let command: IpcCommand
            do {
                command = try IpcCommand.parse(positionals.joined(separator: " "))
            } catch {
                throw CLIError.message("\(error)")
            }
            return .client(command: command, socketPath: socketPath ?? defaultSocketPath)
        }

        let resolvedSocket = socketPath ?? (
            dryRun
                ? "/tmp/macos-thermal-governor-dryrun-\(Darwin.geteuid())/control.sock"
                : defaultSocketPath
        )
        let config = RuntimeConfig(
            dryRun: dryRun,
            debounceMs: (debounceSec ?? defaultDebounceSec) * 1_000,
            cooldownMs: (cooldownSec ?? defaultCooldownSec) * 1_000,
            socketPath: resolvedSocket,
            statePath: statePath ?? defaultStatePath
        )
        return .daemon(config)
    }

    private static func parseBoundedSeconds(_ raw: String, flag: String) throws -> UInt64 {
        guard let value = UInt64(raw), value <= maxConfigDurationSec else {
            throw CLIError.message("Invalid \(flag) value '\(raw)' (expected 0..\(maxConfigDurationSec))")
        }
        return value
    }
}