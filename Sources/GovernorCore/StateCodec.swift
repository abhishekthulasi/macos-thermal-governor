public enum StateDecodeResult: Equatable, Sendable {
    case valid(owned: PowerProfileMask)
    case staleReboot
    case corrupt(reason: String)
}

public enum StateCodec {
    public static let formatVersion = 1

    public static func encode(owned: PowerProfileMask, uptimeSeconds: UInt64) -> String {
        """
        version=\(formatVersion)
        owned=\(owned.rawValue)
        uptime_sec=\(uptimeSeconds)
        """
            + "\n"
    }

    public static func decode(_ content: String, currentUptimeSeconds: UInt64) -> StateDecodeResult {
        var version: Int?
        var ownedBits: UInt8?
        var savedUptime: UInt64?

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmedWhitespace()
            guard !line.isEmpty else { continue }
            guard let eqIdx = line.firstIndex(of: "=") else {
                return .corrupt(reason: "malformed line '\(line)'")
            }
            let key = String(line[..<eqIdx])
            let value = String(line[line.index(after: eqIdx)...])

            switch key {
            case "version":
                guard let v = Int(value) else {
                    return .corrupt(reason: "invalid version '\(value)'")
                }
                version = v
            case "owned":
                guard let bits = UInt8(value), bits <= PowerProfileMask.all.rawValue else {
                    return .corrupt(reason: "invalid owned bitmask '\(value)'")
                }
                ownedBits = bits
            case "uptime_sec":
                guard let u = UInt64(value) else {
                    return .corrupt(reason: "invalid uptime_sec '\(value)'")
                }
                savedUptime = u
            default:
                continue
            }
        }

        guard version == formatVersion else {
            return .corrupt(reason: "unsupported or missing version")
        }
        guard let ownedBits, let savedUptime else {
            return .corrupt(reason: "missing required fields")
        }
        if currentUptimeSeconds < savedUptime {
            return .staleReboot
        }
        return .valid(owned: PowerProfileMask(rawValue: ownedBits))
    }
}