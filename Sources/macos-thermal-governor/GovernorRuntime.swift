import Foundation
import GovernorCore

struct RuntimeConfig: Sendable {
    let dryRun: Bool
    let debounceMs: UInt64
    let cooldownMs: UInt64
    let socketPath: String
    let statePath: String
}

actor GovernorRuntime {
    private enum PendingEvent {
        case thermalChanged(ThermalLevel)
        case externalLpmChanged
        case timerFired(TimerId, UInt64)
        case ipc(IpcCommand, CheckedContinuation<String, Never>)
    }

    private struct TimerEntry {
        let generation: UInt64
        let task: Task<Void, Never>
    }

    private let config: RuntimeConfig
    private let pmset: PmsetAdapter
    private let stateStore: StateStore
    private let startInstant = ContinuousClock.now

    private var controller: GovernorController
    private var recoveredOwned: PowerProfileMask
    private var lastKnownKeys: [PowerProfileMask: PmsetPowerKey] = [:]
    private var timerEntries: [TimerId: TimerEntry] = [:]
    private var nextTimerGeneration: UInt64 = 0

    private var hasStarted = false
    private var isProcessing = false
    private var isShuttingDown = false
    private var pendingEvents: [PendingEvent] = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    init(config: RuntimeConfig) {
        self.config = config
        self.pmset = PmsetAdapter(dryRun: config.dryRun)
        self.stateStore = StateStore(path: config.statePath, dryRun: config.dryRun)
        let recovered = self.stateStore.load()
        self.recoveredOwned = recovered
        self.controller = GovernorController(
            debounceMs: config.debounceMs,
            cooldownMs: config.cooldownMs,
            recoveredOwned: recovered
        )
    }

    func start(initialLevel: ThermalLevel) async {
        guard !isShuttingDown && !hasStarted else { return }
        hasStarted = true
        isProcessing = true

        if !recoveredOwned.isEmpty {
            DaemonLog.info("Recovered daemon-owned LPM profiles from prior crash: \(recoveredOwned)")
        }

        DaemonLog.info(
            "Started (dry_run=\(config.dryRun), debounce=\(config.debounceMs / 1_000)s, cooldown=\(config.cooldownMs / 1_000)s, socket=\(config.socketPath), state=\(config.statePath), initial_thermal=[\(initialLevel.rawValue)] \(initialLevel))"
        )

        if let snapshot = await querySnapshot() {
            let actions = controller.handle(.startup(level: initialLevel, snapshot: snapshot))
            await execute(actions)
        }

        await drainQueue()
    }

    func enqueueThermalChanged(_ level: ThermalLevel) {
        enqueue(.thermalChanged(level))
    }

    func enqueueExternalLpmChanged() {
        enqueue(.externalLpmChanged)
    }

    func handleIpc(_ command: IpcCommand) async -> String {
        guard !isShuttingDown else {
            return "err daemon is shutting down"
        }
        return await withCheckedContinuation { continuation in
            enqueue(.ipc(command, continuation))
        }
    }

    func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        flushPendingAsShuttingDown()

        if isProcessing {
            await withCheckedContinuation { continuation in
                idleWaiters.append(continuation)
            }
        }

        cancelAllTimers()
        let actions = controller.handle(.shutdown)
        await execute(actions)
    }

    private func enqueueTimerFired(id: TimerId, generation: UInt64) {
        enqueue(.timerFired(id, generation))
    }

    private func enqueue(_ event: PendingEvent) {
        guard !isShuttingDown else {
            if case .ipc(_, let continuation) = event {
                continuation.resume(returning: "err daemon is shutting down")
            }
            return
        }

        pendingEvents.append(event)
        guard hasStarted && !isProcessing else { return }

        isProcessing = true
        Task {
            await self.drainQueue()
        }
    }

    private func drainQueue() async {
        while !pendingEvents.isEmpty && !isShuttingDown {
            let event = pendingEvents.removeFirst()
            await process(event)
        }

        if isShuttingDown {
            flushPendingAsShuttingDown()
        }

        isProcessing = false
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func process(_ event: PendingEvent) async {
        switch event {
        case .thermalChanged(let level):
            guard let snapshot = await querySnapshot() else { return }
            let actions = controller.handle(.thermalChanged(level: level, snapshot: snapshot))
            await execute(actions)

        case .externalLpmChanged:
            guard let snapshot = await querySnapshot() else { return }
            let actions = controller.handle(.externalLpmChanged(snapshot: snapshot))
            await execute(actions)

        case .timerFired(let id, let generation):
            guard timerEntries[id]?.generation == generation else { return }
            timerEntries.removeValue(forKey: id)
            guard let snapshot = await querySnapshot() else { return }
            let actions = controller.handle(.timerFired(id: id, snapshot: snapshot))
            await execute(actions)

        case .ipc(let command, let continuation):
            let reply = await processIpc(command)
            continuation.resume(returning: reply)
        }
    }

    private func processIpc(_ command: IpcCommand) async -> String {
        let nowMs = currentMonotonicMs()
        switch command {
        case .status:
            let level = controller.thermalLevel
            return "phase=\(controller.phase) thermal=\(level.rawValue)(\(level)) owned=\(controller.ownedProfiles) snooze_remaining_sec=\(controller.snoozeRemainingSeconds(nowMs: nowMs)) dry_run=\(config.dryRun)"

        case .snooze(let seconds):
            let actions = controller.handle(
                .snoozeRequested(durationMs: seconds * 1_000, nowMs: nowMs)
            )
            await execute(actions)
            return "ok snoozed \(seconds)s"

        case .resume:
            guard let snapshot = await querySnapshot() else {
                return "err pmset unavailable"
            }
            let actions = controller.handle(.resumeRequested(snapshot: snapshot))
            await execute(actions)
            return "ok resumed"
        }
    }

    private func querySnapshot() async -> PmsetSnapshot? {
        do {
            let snapshot = try await pmset.queryCustom()
            if let batteryKey = snapshot.battery?.key {
                lastKnownKeys[.battery] = batteryKey
            }
            if let acKey = snapshot.ac?.key {
                lastKnownKeys[.ac] = acKey
            }
            return snapshot
        } catch {
            DaemonLog.info("pmset query failed; skipping mutation (fail-closed): \(error)")
            return nil
        }
    }

    private func execute(_ actions: [GovernorAction]) async {
        var disableFailed = false

        for action in actions {
            switch action {
            case .armTimer(let id, let delayMs):
                armTimer(id: id, delayMs: delayMs)
            case .cancelTimer(let id):
                cancelTimer(id)
            case .setLpm(let profiles, let enable):
                let ok = await pmset.setLpm(
                    profiles: profiles,
                    enable: enable,
                    keys: lastKnownKeys
                )
                if !enable && !ok {
                    disableFailed = true
                }
            case .persistOwned(let owned):
                if owned.isEmpty && disableFailed {
                    DaemonLog.info("Keeping state file intact because disabling LPM failed")
                } else {
                    stateStore.save(owned: owned)
                }
            case .log(let message):
                DaemonLog.info(message)
            }
        }
    }

    private func armTimer(id: TimerId, delayMs: UInt64) {
        cancelTimer(id)
        nextTimerGeneration &+= 1
        let generation = nextTimerGeneration
        let clampedDelayMs = Int64(min(delayMs, UInt64(Int64.max)))
        let toleranceMs = min(5_000, clampedDelayMs / 10)

        let task = Task { [weak self] in
            do {
                try await Task.sleep(
                    for: .milliseconds(clampedDelayMs),
                    tolerance: toleranceMs > 0 ? .milliseconds(toleranceMs) : nil,
                    clock: .continuous
                )
            } catch {
                return
            }
            await self?.enqueueTimerFired(id: id, generation: generation)
        }
        timerEntries[id] = TimerEntry(generation: generation, task: task)
    }

    private func cancelTimer(_ id: TimerId) {
        if let entry = timerEntries.removeValue(forKey: id) {
            entry.task.cancel()
        }
    }

    private func cancelAllTimers() {
        for entry in timerEntries.values {
            entry.task.cancel()
        }
        timerEntries.removeAll()
    }

    private func flushPendingAsShuttingDown() {
        let queued = pendingEvents
        pendingEvents.removeAll()
        for event in queued {
            if case .ipc(_, let continuation) = event {
                continuation.resume(returning: "err daemon is shutting down")
            }
        }
    }

    private func currentMonotonicMs() -> UInt64 {
        let elapsed = startInstant.duration(to: .now)
        let seconds = elapsed.components.seconds
        let attoseconds = elapsed.components.attoseconds
        guard seconds >= 0 else { return 0 }
        let (secMs, mulOverflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000)
        if mulOverflow { return UInt64.max }
        let fracMs = UInt64(max(0, attoseconds) / 1_000_000_000_000_000)
        let (total, addOverflow) = secMs.addingReportingOverflow(fracMs)
        return addOverflow ? UInt64.max : total
    }
}