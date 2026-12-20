public enum PmsetParseError: Error, Equatable, Sendable, CustomStringConvertible {
    case emptyOutput
    case noSupportedPowerModeKey
    case invalidPowerModeValue(section: String, key: String, rawValue: String)
    case conflictingPowerKeys(section: String)

    public var description: String {
        switch self {
        case .emptyOutput:
            "pmset output was empty"
        case .noSupportedPowerModeKey:
            "pmset output contained neither lowpowermode nor powermode"
        case .invalidPowerModeValue(let section, let key, let rawValue):
            "invalid value '\(rawValue)' for \(key) under \(section)"
        case .conflictingPowerKeys(let section):
            "conflicting lowpowermode and powermode values under \(section)"
        }
    }
}

public enum PmsetParser {
    private enum Section: String {
        case battery = "Battery Power"
        case ac = "AC Power"
    }

    /// Parses `pmset -g custom` output strictly; throws on ambiguous or malformed entries
    /// so callers always fail closed instead of guessing.
    public static func parseCustomOutput(_ output: String) throws(PmsetParseError) -> PmsetSnapshot {
        guard !output.allSatisfy(\.isWhitespace) else {
            throw .emptyOutput
        }

        var currentSection: Section?
        var batteryState: ProfilePowerState?
        var acState: ProfilePowerState?

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmedWhitespace()
            guard !line.isEmpty else { continue }

            if line.hasPrefix("Battery Power:") {
                currentSection = .battery
                continue
            }
            if line.hasPrefix("AC Power:") {
                currentSection = .ac
                continue
            }
            if line.hasSuffix(":") {
                // Any other header (e.g. "UPS Power:") ends the previous section.
                currentSection = nil
                continue
            }

            guard let section = currentSection else { continue }

            let tokens = line.split(whereSeparator: \.isWhitespace)
            guard let first = tokens.first else { continue }

            let key: PmsetPowerKey
            if first == PmsetPowerKey.lowPowerMode.rawValue {
                key = .lowPowerMode
            } else if first == PmsetPowerKey.powerMode.rawValue {
                key = .powerMode
            } else {
                continue
            }

            let remainder = tokens.dropFirst().joined(separator: " ")
            guard tokens.count == 2, let intVal = Int(tokens[1]) else {
                throw .invalidPowerModeValue(
                    section: section.rawValue,
                    key: key.rawValue,
                    rawValue: remainder
                )
            }

            let parsed = ProfilePowerState(key: key, mode: PowerMode(pmsetInt: intVal))
            switch section {
            case .battery:
                batteryState = try merge(existing: batteryState, incoming: parsed, section: section)
            case .ac:
                acState = try merge(existing: acState, incoming: parsed, section: section)
            }
        }

        guard batteryState != nil || acState != nil else {
            throw .noSupportedPowerModeKey
        }

        return PmsetSnapshot(battery: batteryState, ac: acState)
    }

    private static func merge(
        existing: ProfilePowerState?,
        incoming: ProfilePowerState,
        section: Section
    ) throws(PmsetParseError) -> ProfilePowerState {
        guard let existing else { return incoming }
        guard existing.mode == incoming.mode else {
            throw .conflictingPowerKeys(section: section.rawValue)
        }
        // Prefer lowpowermode if both keys exist with matching values.
        return existing.key == .lowPowerMode ? existing : incoming
    }
}