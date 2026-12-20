import GovernorCore
import Testing

// MARK: - Helpers

private func snapshot(
    battery: PowerMode? = .normal,
    ac: PowerMode? = .normal,
    key: PmsetPowerKey = .lowPowerMode
) -> PmsetSnapshot {
    PmsetSnapshot(
        battery: battery.map { ProfilePowerState(key: key, mode: $0) },
        ac: ac.map { ProfilePowerState(key: key, mode: $0) }
    )
}

// MARK: - PowerProfileMask Tests

@Suite("PowerProfileMask")
struct PowerProfileMaskTests {
    @Test("Static constants initialize cleanly and mask out reserved high bits")
    func staticConstantsAndBitMasking() {
        #expect(PowerProfileMask.none.rawValue == 0)
        #expect(PowerProfileMask.battery.rawValue == 1)
        #expect(PowerProfileMask.ac.rawValue == 2)
        #expect(PowerProfileMask.all == [.battery, .ac])
        #expect(PowerProfileMask(rawValue: 0xFF) == .all)
        #expect(PowerProfileMask(rawValue: 0b1111_1100) == .none)
    }
}

// MARK: - PmsetParser Tests

@Suite("PmsetParser")
struct PmsetParserTests {
    @Test("Parses real macOS Battery and AC lowpowermode sections")
    func parsesRealMacOSOutput() throws {
        let output = """
        Battery Power:
         Sleep On Power Button 1
         lowpowermode         1
         standby              1
        AC Power:
         Sleep On Power Button 1
         lowpowermode         0
         standby              1
        """

        let parsed = try PmsetParser.parseCustomOutput(output)
        #expect(parsed.battery == ProfilePowerState(key: .lowPowerMode, mode: .lowPower))
        #expect(parsed.ac == ProfilePowerState(key: .lowPowerMode, mode: .normal))
        #expect(parsed.lpmEnabledProfiles == .battery)
        #expect(parsed.eligibleToThrottleProfiles == .ac)
    }

    @Test("Handles CRLF line endings and tab-padded lines")
    func handlesCrlfAndTabs() throws {
        let output = "\tBattery Power:\r\n\tlowpowermode\t1\r\nAC Power:\r\n  lowpowermode   0  \r\n"
        let parsed = try PmsetParser.parseCustomOutput(output)
        #expect(parsed.lpmEnabledProfiles == .battery)
        #expect(parsed.eligibleToThrottleProfiles == .ac)
    }

    @Test("Parses newer powermode key including High Power Mode (2)")
    func parsesPowerModeWithHighPower() throws {
        let output = """
        Battery Power:
         powermode            0
        AC Power:
         powermode            2
        """

        let parsed = try PmsetParser.parseCustomOutput(output)
        #expect(parsed.battery == ProfilePowerState(key: .powerMode, mode: .normal))
        #expect(parsed.ac == ProfilePowerState(key: .powerMode, mode: .highPower))
        #expect(parsed.lpmEnabledProfiles == .none)
        #expect(parsed.eligibleToThrottleProfiles == .battery)
    }

    @Test("Does not leak keys from UPS Power or unknown sections into AC Power")
    func isolatesUnknownSections() throws {
        let output = """
        AC Power:
         lowpowermode         0
        UPS Power:
         lowpowermode         1
        """

        let parsed = try PmsetParser.parseCustomOutput(output)
        #expect(parsed.battery == nil)
        #expect(parsed.ac == ProfilePowerState(key: .lowPowerMode, mode: .normal))
        #expect(parsed.eligibleToThrottleProfiles == .ac)
    }

    @Test("Fails closed on empty, missing keys, non-numeric, or extra tokens")
    func failsClosedOnMalformedOutput() {
        #expect(throws: PmsetParseError.emptyOutput) {
            try PmsetParser.parseCustomOutput("   \n\t\n")
        }

        let noKeys = """
        Battery Power:
         standby 1
        AC Power:
         standby 1
        """
        #expect(throws: PmsetParseError.noSupportedPowerModeKey) {
            try PmsetParser.parseCustomOutput(noKeys)
        }

        let badValue = """
        Battery Power:
         lowpowermode yes
        """
        #expect(throws: PmsetParseError.invalidPowerModeValue(
            section: "Battery Power",
            key: "lowpowermode",
            rawValue: "yes"
        )) {
            try PmsetParser.parseCustomOutput(badValue)
        }

        let extraToken = """
        AC Power:
         lowpowermode 0 extra
        """
        #expect(throws: PmsetParseError.invalidPowerModeValue(
            section: "AC Power",
            key: "lowpowermode",
            rawValue: "0 extra"
        )) {
            try PmsetParser.parseCustomOutput(extraToken)
        }
    }

    @Test("Fails closed if lowpowermode and powermode disagree in the same section")
    func failsClosedOnConflictingKeys() {
        let conflicting = """
        Battery Power:
         lowpowermode 0
         powermode 1
        """
        #expect(throws: PmsetParseError.conflictingPowerKeys(section: "Battery Power")) {
            try PmsetParser.parseCustomOutput(conflicting)
        }
    }
}

// MARK: - StateCodec Tests

@Suite("StateCodec")
struct StateCodecTests {
    @Test("Round-trips valid state within the same boot session")
    func roundTripsValidState() {
        let encoded = StateCodec.encode(owned: [.battery, .ac], uptimeSeconds: 500)
        let decoded = StateCodec.decode(encoded, currentUptimeSeconds: 620)
        #expect(decoded == .valid(owned: .all))
    }

    @Test("Marks state stale when system uptime decreased after reboot")
    func detectsRebootViaUptime() {
        let encoded = StateCodec.encode(owned: .ac, uptimeSeconds: 9_000)
        let decoded = StateCodec.decode(encoded, currentUptimeSeconds: 120)
        #expect(decoded == .staleReboot)
    }

    @Test("Rejects corrupt, out-of-range bitmask, and unsupported version files", arguments: [
        "",
        "version=2\nowned=1\nuptime_sec=10\n",
        "version=1\nowned=4\nuptime_sec=10\n",
        "version=1\nowned=abc\nuptime_sec=10\n",
        "version=1\nowned=1\n",
    ])
    func rejectsCorruptPayloads(payload: String) {
        let decoded = StateCodec.decode(payload, currentUptimeSeconds: 100)
        if case .corrupt = decoded {
            // Expected
        } else {
            Issue.record("Expected .corrupt for payload: \(payload.debugDescription), got \(decoded)")
        }
    }
}

// MARK: - IpcProtocol Tests

@Suite("IpcCommand")
struct IpcProtocolTests {
    @Test("Parses valid commands and clamps positive snooze bounds")
    func parsesValidCommands() throws {
        #expect(try IpcCommand.parse("status\n") == .status)
        #expect(try IpcCommand.parse("  resume  ") == .resume)
        #expect(try IpcCommand.parse("snooze") == .snooze(seconds: 3_600))
        #expect(try IpcCommand.parse("snooze 30") == .snooze(seconds: 60))
        #expect(try IpcCommand.parse("snooze 1800") == .snooze(seconds: 1_800))
        #expect(try IpcCommand.parse("snooze 999999999") == .snooze(seconds: 86_400))
    }

    @Test("Rejects empty, unknown, zero, negative, non-numeric, and extra-arg inputs", arguments: [
        "",
        "   \n",
        "reboot",
        "status now",
        "resume please",
        "snooze 0",
        "snooze -60",
        "snooze abc",
        "snooze 600 extra",
        "status\nresume",
    ])
    func rejectsInvalidCommands(input: String) {
        #expect(throws: IpcCommandError.self) {
            try IpcCommand.parse(input)
        }
    }
}

// MARK: - GovernorController Tests

@Suite("GovernorController")
struct GovernorControllerTests {
    @Test("Short .fair burst subsides before debounce without mutating pmset")
    func shortFairBurstDoesNotEnableLpm() {
        var ctrl = GovernorController(debounceMs: 45_000, cooldownMs: 120_000)

        let a1 = ctrl.handle(.thermalChanged(level: .fair, snapshot: snapshot()))
        #expect(ctrl.phase == .debouncing)
        #expect(a1.contains(.armTimer(id: .debounce, delayMs: 45_000)))
        #expect(!a1.contains(where: { if case .setLpm = $0 { return true }; return false }))

        let a2 = ctrl.handle(.thermalChanged(level: .nominal, snapshot: snapshot()))
        #expect(ctrl.phase == .idle)
        #expect(a2.contains(.cancelTimer(.debounce)))
    }

    @Test("Escalation from .fair to .serious cancels debounce and engages immediately")
    func escalationFromFairToSeriousCancelsDebounce() {
        var ctrl = GovernorController(debounceMs: 45_000, cooldownMs: 120_000)
        _ = ctrl.handle(.thermalChanged(level: .fair, snapshot: snapshot()))
        #expect(ctrl.phase == .debouncing)

        let actions = ctrl.handle(.thermalChanged(level: .serious, snapshot: snapshot()))
        #expect(ctrl.phase == .throttled(owned: .all))
        #expect(actions.contains(.cancelTimer(.debounce)))
        #expect(actions.contains(.setLpm(profiles: .all, enable: true)))
    }

    @Test("Sustained .fair respects user Battery LPM and High Power Mode, then cools down")
    func respectsUserProfilesAndCoolsDown() {
        var ctrl = GovernorController(debounceMs: 45_000, cooldownMs: 120_000)
        let userBatteryLpm = snapshot(battery: .lowPower, ac: .normal)

        _ = ctrl.handle(.thermalChanged(level: .fair, snapshot: userBatteryLpm))
        let engage = ctrl.handle(.timerFired(id: .debounce, snapshot: userBatteryLpm))

        #expect(ctrl.phase == .throttled(owned: .ac))
        #expect(engage.contains(.setLpm(profiles: .ac, enable: true)))

        let coolStart = ctrl.handle(.thermalChanged(
            level: .nominal,
            snapshot: snapshot(battery: .lowPower, ac: .lowPower)
        ))
        #expect(ctrl.phase == .coolingDown(owned: .ac))
        #expect(coolStart.contains(.armTimer(id: .cooldown, delayMs: 120_000)))

        let coolEnd = ctrl.handle(.timerFired(
            id: .cooldown,
            snapshot: snapshot(battery: .lowPower, ac: .lowPower)
        ))
        #expect(ctrl.phase == .idle)
        #expect(coolEnd.contains(.setLpm(profiles: .ac, enable: false)))
        #expect(coolEnd.contains(.persistOwned(.none)))
    }

    @Test("Never clobbers user High Power Mode (powermode 2)")
    func neverClobbersHighPowerMode() {
        var ctrl = GovernorController(debounceMs: 0, cooldownMs: 120_000)
        let highPowerAc = snapshot(battery: .normal, ac: .highPower, key: .powerMode)

        let actions = ctrl.handle(.thermalChanged(level: .serious, snapshot: highPowerAc))
        #expect(ctrl.phase == .throttled(owned: .battery))
        #expect(actions.contains(.setLpm(profiles: .battery, enable: true)))
    }

    @Test("Write-ahead invariant: persistOwned strictly precedes setLpm(enable: true)")
    func writeAheadOrderingInvariant() throws {
        var ctrl = GovernorController(debounceMs: 45_000, cooldownMs: 120_000)
        let actions = ctrl.handle(.thermalChanged(level: .serious, snapshot: snapshot()))

        let persistIdx = try #require(actions.firstIndex(of: .persistOwned(.all)))
        let setIdx = try #require(actions.firstIndex(of: .setLpm(profiles: .all, enable: true)))
        #expect(persistIdx < setIdx)
    }

    @Test("Echo from own pmset write is no-op; manual user disable immediately yields")
    func echoIsNoopAndManualDisableYields() {
        var ctrl = GovernorController(debounceMs: 0, cooldownMs: 120_000)
        _ = ctrl.handle(.thermalChanged(level: .serious, snapshot: snapshot()))

        let echo = ctrl.handle(.externalLpmChanged(
            snapshot: snapshot(battery: .lowPower, ac: .lowPower)
        ))
        #expect(echo.isEmpty)
        #expect(ctrl.phase == .throttled(owned: .all))

        let userOverride = ctrl.handle(.externalLpmChanged(
            snapshot: snapshot(battery: .normal, ac: .normal)
        ))
        #expect(ctrl.phase == .idle)
        #expect(userOverride.contains(.persistOwned(.none)))
    }

    @Test("External disable in Idle re-evaluates hot thermal state")
    func externalDisableInIdleReevaluatesHotState() {
        var ctrl = GovernorController(debounceMs: 45_000, cooldownMs: 120_000)
        _ = ctrl.handle(.thermalChanged(
            level: .serious,
            snapshot: snapshot(battery: .lowPower, ac: .lowPower)
        ))
        #expect(ctrl.phase == .idle)

        let actions = ctrl.handle(.externalLpmChanged(snapshot: snapshot()))
        #expect(ctrl.phase == .throttled(owned: .all))
        #expect(actions.contains(.setLpm(profiles: .all, enable: true)))
    }

    @Test("Partial and full external LPM disable during cooldown updates ownership and cancels timer")
    func externalDisableDuringCooldown() {
        var ctrl = GovernorController(debounceMs: 0, cooldownMs: 120_000)
        _ = ctrl.handle(.thermalChanged(level: .serious, snapshot: snapshot()))
        _ = ctrl.handle(.thermalChanged(
            level: .nominal,
            snapshot: snapshot(battery: .lowPower, ac: .lowPower)
        ))

        let partial = ctrl.handle(.externalLpmChanged(
            snapshot: snapshot(battery: .normal, ac: .lowPower)
        ))
        #expect(ctrl.phase == .coolingDown(owned: .ac))
        #expect(partial.contains(.persistOwned(.ac)))
        #expect(!partial.contains(.cancelTimer(.cooldown)))

        let full = ctrl.handle(.externalLpmChanged(
            snapshot: snapshot(battery: .normal, ac: .normal)
        ))
        #expect(ctrl.phase == .idle)
        #expect(full.contains(.persistOwned(.none)))
        #expect(full.contains(.cancelTimer(.cooldown)))
    }

    @Test("Startup crash recovery reconciles offline user changes before evaluating thermal state")
    func startupCrashRecoveryReconcilesOfflineChanges() {
        // Case 1: AC still enabled -> enters cooldown at nominal
        var ctrl1 = GovernorController(debounceMs: 45_000, cooldownMs: 120_000, recoveredOwned: .ac)
        let a1 = ctrl1.handle(.startup(
            level: .nominal,
            snapshot: snapshot(battery: .normal, ac: .lowPower)
        ))
        #expect(ctrl1.phase == .coolingDown(owned: .ac))
        #expect(a1.contains(.armTimer(id: .cooldown, delayMs: 120_000)))

        // Case 2: User already disabled AC while daemon was dead -> drops ownership cleanly without pmset write
        var ctrl2 = GovernorController(debounceMs: 45_000, cooldownMs: 120_000, recoveredOwned: .ac)
        let a2 = ctrl2.handle(.startup(
            level: .nominal,
            snapshot: snapshot(battery: .normal, ac: .normal)
        ))
        #expect(ctrl2.phase == .idle)
        #expect(a2.contains(.persistOwned(.none)))
        #expect(!a2.contains(where: { if case .setLpm = $0 { return true }; return false }))
    }

    @Test("Snooze releases LPM, tracks remaining time without overflow, and re-engages on expiry")
    func snoozeLifecycleAndOverflowSafety() {
        var ctrl = GovernorController(debounceMs: 0, cooldownMs: 120_000)
        _ = ctrl.handle(.thermalChanged(level: .serious, snapshot: snapshot()))

        let snooze = ctrl.handle(.snoozeRequested(durationMs: 3_600_000, nowMs: 2_000))
        #expect(ctrl.phase == .snoozed(untilMs: 3_602_000))
        #expect(ctrl.snoozeRemainingSeconds(nowMs: 1_802_000) == 1_800)
        #expect(snooze.contains(.setLpm(profiles: .all, enable: false)))
        #expect(snooze.contains(.armTimer(id: .snooze, delayMs: 3_600_000)))

        // Saturating overflow safety
        _ = ctrl.handle(.snoozeRequested(durationMs: 60_000, nowMs: UInt64.max - 10))
        #expect(ctrl.phase == .snoozed(untilMs: UInt64.max))

        let resume = ctrl.handle(.timerFired(id: .snooze, snapshot: snapshot()))
        #expect(ctrl.phase == .throttled(owned: .all))
        #expect(resume.contains(.setLpm(profiles: .all, enable: true)))
    }

    @Test("Shutdown releases only daemon-owned profiles")
    func shutdownReleasesOwnedProfiles() {
        var ctrl = GovernorController(debounceMs: 0, cooldownMs: 120_000)
        _ = ctrl.handle(.thermalChanged(
            level: .critical,
            snapshot: snapshot(battery: .lowPower, ac: .normal)
        ))

        let shutdown = ctrl.handle(.shutdown)
        #expect(ctrl.phase == .idle)
        #expect(shutdown.contains(.setLpm(profiles: .ac, enable: false)))
        #expect(shutdown.contains(.persistOwned(.none)))
    }
}