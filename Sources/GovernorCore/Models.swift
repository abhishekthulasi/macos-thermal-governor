public enum ThermalLevel: Int, Comparable, CaseIterable, Sendable, CustomStringConvertible {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    /// Maps `ProcessInfo.ThermalState.rawValue` safely, clamping any future higher values to `.critical`.
    public init(rawThermalState: Int) {
        if rawThermalState <= 0 {
            self = .nominal
        } else if rawThermalState == 1 {
            self = .fair
        } else if rawThermalState == 2 {
            self = .serious
        } else {
            self = .critical
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var description: String {
        switch self {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        }
    }
}

public struct PowerProfileMask: OptionSet, Hashable, Sendable, CustomStringConvertible {
    private static let validBitsMask: UInt8 = (1 << 0) | (1 << 1)

    public let rawValue: UInt8

    public static let none: Self = []
    public static let battery = Self(rawValue: 1 << 0)
    public static let ac = Self(rawValue: 1 << 1)
    public static let all = Self(rawValue: validBitsMask)

    public init(rawValue: UInt8) {
        self.rawValue = rawValue & Self.validBitsMask
    }

    public var description: String {
        switch self {
        case .none: "none"
        case .battery: "battery"
        case .ac: "ac"
        default: "battery+ac"
        }
    }
}

public enum PmsetPowerKey: String, Equatable, Sendable {
    case lowPowerMode = "lowpowermode"
    case powerMode = "powermode"
}

public enum PowerMode: Equatable, Sendable, CustomStringConvertible {
    case normal
    case lowPower
    case highPower
    case unknown(Int)

    public init(pmsetInt value: Int) {
        switch value {
        case 0: self = .normal
        case 1: self = .lowPower
        case 2: self = .highPower
        default: self = .unknown(value)
        }
    }

    public var description: String {
        switch self {
        case .normal: "normal(0)"
        case .lowPower: "low_power(1)"
        case .highPower: "high_power(2)"
        case .unknown(let v): "unknown(\(v))"
        }
    }
}

public struct ProfilePowerState: Equatable, Sendable {
    public let key: PmsetPowerKey
    public let mode: PowerMode

    public init(key: PmsetPowerKey, mode: PowerMode) {
        self.key = key
        self.mode = mode
    }
}

public struct PmsetSnapshot: Equatable, Sendable {
    public let battery: ProfilePowerState?
    public let ac: ProfilePowerState?

    public init(battery: ProfilePowerState?, ac: ProfilePowerState?) {
        self.battery = battery
        self.ac = ac
    }

    public var availableProfiles: PowerProfileMask {
        var mask: PowerProfileMask = .none
        if battery != nil { mask.insert(.battery) }
        if ac != nil { mask.insert(.ac) }
        return mask
    }

    /// Profiles currently in Low Power Mode (`1`).
    public var lpmEnabledProfiles: PowerProfileMask {
        var mask: PowerProfileMask = .none
        if battery?.mode == .lowPower { mask.insert(.battery) }
        if ac?.mode == .lowPower { mask.insert(.ac) }
        return mask
    }

    /// Profiles currently in `.normal` (`0`), eligible for daemon takeover without clobbering
    /// user-enabled Low Power Mode (`1`) or High Power Mode (`2`).
    public var eligibleToThrottleProfiles: PowerProfileMask {
        var mask: PowerProfileMask = .none
        if battery?.mode == .normal { mask.insert(.battery) }
        if ac?.mode == .normal { mask.insert(.ac) }
        return mask
    }

    public func key(for profile: PowerProfileMask) -> PmsetPowerKey? {
        switch profile {
        case .battery: battery?.key
        case .ac: ac?.key
        default: nil
        }
    }
}

extension StringProtocol {
    /// Trims leading and trailing whitespace (including newlines) using pure Swift stdlib.
    func trimmedWhitespace() -> SubSequence {
        guard let start = firstIndex(where: { !$0.isWhitespace }),
              let end = lastIndex(where: { !$0.isWhitespace })
        else {
            return self[endIndex..<endIndex]
        }
        return self[start...end]
    }
}