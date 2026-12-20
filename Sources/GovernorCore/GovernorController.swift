public enum TimerId: String, Equatable, Hashable, Sendable {
    case debounce
    case cooldown
    case snooze
}

public enum GovernorPhase: Equatable, Sendable, CustomStringConvertible {
    case idle
    case debouncing
    case throttled(owned: PowerProfileMask)
    case coolingDown(owned: PowerProfileMask)
    case snoozed(untilMs: UInt64)

    public var description: String {
        switch self {
        case .idle: "idle"
        case .debouncing: "debouncing"
        case .throttled: "throttled"
        case .coolingDown: "cooling_down"
        case .snoozed: "snoozed"
        }
    }
}

public enum GovernorEvent: Equatable, Sendable {
    case startup(level: ThermalLevel, snapshot: PmsetSnapshot)
    case thermalChanged(level: ThermalLevel, snapshot: PmsetSnapshot)
    case timerFired(id: TimerId, snapshot: PmsetSnapshot)
    case externalLpmChanged(snapshot: PmsetSnapshot)
    case snoozeRequested(durationMs: UInt64, nowMs: UInt64)
    case resumeRequested(snapshot: PmsetSnapshot)
    case shutdown
}

public enum GovernorAction: Equatable, Sendable {
    case armTimer(id: TimerId, delayMs: UInt64)
    case cancelTimer(TimerId)
    case setLpm(profiles: PowerProfileMask, enable: Bool)
    case persistOwned(PowerProfileMask)
    case log(String)
}

public struct GovernorController: Sendable {
    public private(set) var phase: GovernorPhase
    public private(set) var thermalLevel: ThermalLevel
    public let debounceMs: UInt64
    public let cooldownMs: UInt64

    public init(
        debounceMs: UInt64 = 45_000,
        cooldownMs: UInt64 = 120_000,
        recoveredOwned: PowerProfileMask = .none
    ) {
        self.phase = recoveredOwned.isEmpty ? .idle : .throttled(owned: recoveredOwned)
        self.thermalLevel = .nominal
        self.debounceMs = debounceMs
        self.cooldownMs = cooldownMs
    }

    public var ownedProfiles: PowerProfileMask {
        switch phase {
        case .throttled(let owned), .coolingDown(let owned):
            owned
        default:
            .none
        }
    }

    public func snoozeRemainingSeconds(nowMs: UInt64) -> UInt64 {
        guard case .snoozed(let untilMs) = phase, untilMs > nowMs else {
            return 0
        }
        return (untilMs - nowMs) / 1_000
    }

    public mutating func handle(_ event: GovernorEvent) -> [GovernorAction] {
        var actions: [GovernorAction] = []

        switch event {
        case .startup(let level, let snapshot):
            if case .throttled(let owned) = phase {
                let stillOwned = owned.intersection(snapshot.lpmEnabledProfiles)
                if stillOwned != owned {
                    actions.append(.log(
                        "Recovered LPM profiles changed while daemon was offline (\(owned) -> \(stillOwned))"
                    ))
                    actions.append(.persistOwned(stillOwned))
                    phase = stillOwned.isEmpty ? .idle : .throttled(owned: stillOwned)
                }
            }
            thermalLevel = level
            evaluateThermal(snapshot: snapshot, actions: &actions)

        case .thermalChanged(let level, let snapshot):
            let previous = thermalLevel
            thermalLevel = level
            if previous != level {
                actions.append(.log(
                    "Thermal state: [\(previous.rawValue)] \(previous) -> [\(level.rawValue)] \(level)"
                ))
            }
            evaluateThermal(snapshot: snapshot, actions: &actions)

        case .timerFired(let id, let snapshot):
            switch (id, phase) {
            case (.debounce, .debouncing):
                if thermalLevel >= .fair {
                    engageThrottle(snapshot: snapshot, actions: &actions)
                } else {
                    phase = .idle
                }
            case (.cooldown, .coolingDown(let owned)):
                if thermalLevel == .nominal {
                    releaseThrottle(owned: owned, actions: &actions)
                    phase = .idle
                } else {
                    phase = .throttled(owned: owned)
                }
            case (.snooze, .snoozed):
                actions.append(.log("Snooze expired; resuming thermal control"))
                phase = .idle
                evaluateThermal(snapshot: snapshot, actions: &actions)
            default:
                break
            }

        case .externalLpmChanged(let snapshot):
            switch phase {
            case .idle:
                evaluateThermal(snapshot: snapshot, actions: &actions)

            case .throttled(let owned):
                let stillOwned = owned.intersection(snapshot.lpmEnabledProfiles)
                if stillOwned != owned {
                    actions.append(.log(
                        "User manually changed LPM; releasing ownership (\(owned) -> \(stillOwned))"
                    ))
                    actions.append(.persistOwned(stillOwned))
                    phase = stillOwned.isEmpty ? .idle : .throttled(owned: stillOwned)
                }

            case .coolingDown(let owned):
                let stillOwned = owned.intersection(snapshot.lpmEnabledProfiles)
                if stillOwned != owned {
                    actions.append(.log(
                        "User manually changed LPM during cooldown (\(owned) -> \(stillOwned))"
                    ))
                    actions.append(.persistOwned(stillOwned))
                    if stillOwned.isEmpty {
                        actions.append(.cancelTimer(.cooldown))
                        phase = .idle
                    } else {
                        phase = .coolingDown(owned: stillOwned)
                    }
                }

            case .debouncing:
                if snapshot.eligibleToThrottleProfiles.isEmpty {
                    actions.append(.cancelTimer(.debounce))
                    phase = .idle
                    actions.append(.log(
                        "All profiles became user-managed during debounce; cancelling timer"
                    ))
                }

            case .snoozed:
                break
            }

        case .snoozeRequested(let durationMs, let nowMs):
            switch phase {
            case .debouncing:
                actions.append(.cancelTimer(.debounce))
            case .throttled(let owned):
                releaseThrottle(owned: owned, actions: &actions)
            case .coolingDown(let owned):
                actions.append(.cancelTimer(.cooldown))
                releaseThrottle(owned: owned, actions: &actions)
            case .snoozed:
                actions.append(.cancelTimer(.snooze))
            case .idle:
                break
            }
            let (sum, overflow) = nowMs.addingReportingOverflow(durationMs)
            let untilMs = overflow ? UInt64.max : sum
            phase = .snoozed(untilMs: untilMs)
            actions.append(.armTimer(id: .snooze, delayMs: durationMs))
            actions.append(.log("Snoozed thermal LPM control for \(durationMs / 1_000)s"))

        case .resumeRequested(let snapshot):
            if case .snoozed = phase {
                actions.append(.cancelTimer(.snooze))
                actions.append(.log("Snooze cleared; resuming thermal control"))
                phase = .idle
                evaluateThermal(snapshot: snapshot, actions: &actions)
            }

        case .shutdown:
            switch phase {
            case .throttled(let owned), .coolingDown(let owned):
                releaseThrottle(owned: owned, actions: &actions)
                phase = .idle
            case .debouncing:
                actions.append(.cancelTimer(.debounce))
                phase = .idle
            case .snoozed:
                actions.append(.cancelTimer(.snooze))
                phase = .idle
            case .idle:
                break
            }
        }

        return actions
    }

    private mutating func evaluateThermal(
        snapshot: PmsetSnapshot,
        actions: inout [GovernorAction]
    ) {
        switch phase {
        case .snoozed:
            break

        case .idle:
            guard thermalLevel >= .fair else { return }
            if snapshot.eligibleToThrottleProfiles.isEmpty {
                actions.append(.log(
                    "All profiles already user-managed (LPM or High Power Mode); no action needed"
                ))
                return
            }
            if thermalLevel >= .serious || debounceMs == 0 {
                engageThrottle(snapshot: snapshot, actions: &actions)
            } else {
                phase = .debouncing
                actions.append(.armTimer(id: .debounce, delayMs: debounceMs))
                actions.append(.log(
                    "Fair thermal state detected; debouncing for \(debounceMs / 1_000)s before enabling LPM"
                ))
            }

        case .debouncing:
            if thermalLevel >= .serious {
                actions.append(.cancelTimer(.debounce))
                engageThrottle(snapshot: snapshot, actions: &actions)
            } else if thermalLevel == .nominal {
                actions.append(.cancelTimer(.debounce))
                phase = .idle
                actions.append(.log("Thermal burst subsided before debounce elapsed"))
            }

        case .throttled(let owned):
            if thermalLevel == .nominal {
                if cooldownMs == 0 {
                    releaseThrottle(owned: owned, actions: &actions)
                    phase = .idle
                } else {
                    phase = .coolingDown(owned: owned)
                    actions.append(.armTimer(id: .cooldown, delayMs: cooldownMs))
                    actions.append(.log(
                        "Thermal state nominal; arming \(cooldownMs / 1_000)s continuous cooldown"
                    ))
                }
            }

        case .coolingDown(let owned):
            if thermalLevel >= .fair {
                actions.append(.cancelTimer(.cooldown))
                phase = .throttled(owned: owned)
                actions.append(.log("Thermal pressure returned; cancelled cooldown"))
            }
        }
    }

    private mutating func engageThrottle(
        snapshot: PmsetSnapshot,
        actions: inout [GovernorAction]
    ) {
        let toOwn = snapshot.eligibleToThrottleProfiles
        guard !toOwn.isEmpty else {
            actions.append(.log(
                "All profiles already user-managed (LPM or High Power Mode); no action needed"
            ))
            phase = .idle
            return
        }
        phase = .throttled(owned: toOwn)
        // Write-ahead invariant: persist ownership BEFORE mutating pmset so SIGKILL stays recoverable.
        actions.append(.persistOwned(toOwn))
        actions.append(.setLpm(profiles: toOwn, enable: true))
    }

    private func releaseThrottle(
        owned: PowerProfileMask,
        actions: inout [GovernorAction]
    ) {
        actions.append(.setLpm(profiles: owned, enable: false))
        actions.append(.persistOwned(.none))
    }
}