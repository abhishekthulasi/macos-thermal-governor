public enum IpcCommand: Equatable, Sendable {
    case status
    case resume
    case snooze(seconds: UInt64)

    public static let defaultSnoozeSeconds: UInt64 = 3_600
    public static let minSnoozeSeconds: UInt64 = 60
    public static let maxSnoozeSeconds: UInt64 = 86_400

    public static func parse(_ raw: String) throws(IpcCommandError) -> Self {
        let tokens = raw.split(whereSeparator: \.isWhitespace)

        guard let verb = tokens.first else {
            throw .emptyCommand
        }

        switch verb {
        case "status":
            guard tokens.count == 1 else {
                throw .unexpectedArguments(command: "status")
            }
            return .status
        case "resume":
            guard tokens.count == 1 else {
                throw .unexpectedArguments(command: "resume")
            }
            return .resume
        case "snooze":
            if tokens.count == 1 {
                return .snooze(seconds: defaultSnoozeSeconds)
            }
            guard tokens.count == 2 else {
                throw .unexpectedArguments(command: "snooze")
            }
            guard let requested = UInt64(tokens[1]), requested > 0 else {
                throw .invalidSnoozeDuration(String(tokens[1]))
            }
            let clamped = min(max(requested, minSnoozeSeconds), maxSnoozeSeconds)
            return .snooze(seconds: clamped)
        default:
            throw .unknownCommand(String(verb))
        }
    }
}

public enum IpcCommandError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyCommand
    case unknownCommand(String)
    case unexpectedArguments(command: String)
    case invalidSnoozeDuration(String)

    public var description: String {
        switch self {
        case .emptyCommand:
            "err commands: snooze [secs] | resume | status"
        case .unknownCommand(let cmd):
            "err unknown command '\(cmd)'; commands: snooze [secs] | resume | status"
        case .unexpectedArguments(let cmd):
            "err unexpected arguments for '\(cmd)'"
        case .invalidSnoozeDuration(let raw):
            "err invalid snooze duration '\(raw)' (expected positive seconds, clamped to 60..86400)"
        }
    }
}