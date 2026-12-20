/// A lightweight, cumulative progress beacon. Ticks are safe to drop —
/// every field is current state, never a delta — so the stream buffers
/// newest-only and a slow consumer never applies backpressure to the
/// simulation (§4.3). World data (dirty tiles, events) travels through
/// `pullSnapshot(since:)`, where the consumer's own watermark guarantees no
/// delta is ever lost.
public struct SimTick: Sendable {
    public let stepCount: UInt64
    public let stats: SimulationStats
    public let generation: UInt64
    public let isDead: Bool
    /// The transport mode at publication (review fix phase, Batch 1).
    public let mode: TransportMode
    /// `mode == .running`: the run loop is stepping.
    public var isRunning: Bool { mode == .running }
    public let stepBackAvailable: Int
    public let usesAlgebraicReversal: Bool
    /// Exponentially smoothed measured rate while the transport is busy in
    /// any mode — running, jumping or searching; 0 when idle.
    public let actualStepsPerSecond: Double
    /// Approximate engine grid storage (§7.8 memory budgets).
    /// The run's approximate memory: grid, undo ring and detector layer
    /// (both twins in a comparison) — what the §7.8 policy measures (F013).
    public let memoryBytes: Int
    /// The head cap in force — the writer's in a restored world, else the
    /// build's `max(spawn cap, initial heads)`: what a document records as
    /// the cap that shaped a spawning run (Q29).
    public let headCap: Int
}

import Foundation

/// The transport's state — one explicit mode instead of inference from
/// `isRunning` (review §1.4). Exactly one stepping loop owns the simulator
/// at a time: the run loop while `.running`; a headless jump or a chunked
/// manual step / step-back while `.jumping`; a run-to-event search while
/// `.searching`. Every transport entry point refuses while another loop
/// holds the mode, so two loops can never interleave on the same world.
public enum TransportMode: String, Hashable, Codable, Sendable {
    case idle
    case running
    case jumping
    case searching
}

/// Why `SimulationController.runToNextEvent` returned (F102: the Lab words
/// its explanation from this instead of assuming the budget ran out).
public enum SearchOutcome: Hashable, Sendable {
    /// Stopped on the step of a new event.
    case found
    /// `maxSteps` executed without an event.
    case budgetExhausted
    /// The task was cancelled; the run stays where the search stopped.
    case cancelled
    /// No live heads — nothing was stepped.
    case dead
    /// A §7.8 memory limit paused the search (its event is queued for the
    /// next pull); nothing more was stepped.
    case memoryCap
    /// Another headless operation was in flight — nothing was stepped.
    case refused
}

/// The run-loop owner — SPEC.md §4.3. Owns a `Simulator` (never shared),
/// steps it in adaptive batches targeting ~6 ms, and announces progress via
/// an `AsyncStream` of ticks. Consumers pull world deltas with their own
/// generation watermark. Speed range 1…10⁸ steps/s plus Max; `jump(toStep:)`
/// is headless and cancellable.
public actor SimulationController {
    private let simulator: Simulator
    /// Non-nil while a §6.4 perturbation comparison is active; its baseline
    /// IS `simulator`, so every snapshot/stats path serves the canvas world
    /// unchanged and all transport routes through the lockstep pair.
    private let twin: TwinRun?
    private var runTask: Task<Void, Never>?
    private var subscribers: [Int: AsyncStream<SimTick>.Continuation] = [:]
    private var nextSubscriberID = 0
    /// Events drained from the simulator, awaiting the next snapshot pull.
    private var pendingEvents: [SimulationEvent] = []
    /// Events drained from the perturbed twin, awaiting a comparison pull.
    private var pendingTwinEvents: [SimulationEvent] = []

    /// Steps per second; nil means Max (unthrottled).
    public private(set) var stepsPerSecond: Double?
    /// Which loop owns the simulator right now (see `TransportMode`).
    public private(set) var mode: TransportMode = .idle
    /// `mode == .running`.
    public var isRunning: Bool { mode == .running }
    /// Bumped by every `play()`: a run loop that finds a newer generation,
    /// or a mode it no longer owns, when it winds down leaves the transport
    /// state alone (a loop cancelled by `pause()` can resume its final
    /// iteration after a newer `play()` or a headless operation took over).
    private var runGeneration: UInt64 = 0
    /// Exponentially smoothed measured rate of whichever loop is stepping.
    private var measuredRate: Double = 0

    /// §7.8 memory budgets, author-revised (QUESTIONS.md Q12): the soft
    /// threshold auto-pauses once — past it the world is too large to watch
    /// usefully — and a deliberate resume runs on to the hard cap, which
    /// pauses persistently. Never crash, never silently discard state.
    public let memorySoftLimit: Int
    public let memoryHardLimit: Int
    private var softLimitAnnounced = false
    private var hardLimitAnnounced = false
    /// Boundary halts already acknowledged (QUESTIONS.md Q25): a run pauses
    /// — and a jump or manual step stops — at the end of the batch in
    /// which a head reached the edge of the representable grid, so the
    /// halt is explained before anything else happens; a deliberate resume
    /// continues with the survivors.
    private var boundaryHaltsSeen = 0
    /// Head-cap episodes already acknowledged (SPEC §7's "halt-on-cap with
    /// event", review F001): a run pauses — and a jump or manual step stops
    /// — at the end of the batch in which a cap episode began, so the
    /// suppression is explained; a deliberate resume continues, and only
    /// the next NEW episode (after a spawn succeeded or the population
    /// shrank) pauses again.
    private var capEpisodesSeen = 0

    /// Adaptive batch size targeting ~6 ms of stepping per batch. Starts
    /// small and grows ×4 per batch (a fast single-head rule reaches its
    /// ~150k-step batch within ~40 ms); the floor is one step, because a
    /// step can cost a millisecond in a 4,000-head world (M6's SIR: the
    /// previous 4,096 start and 256 floor meant a 3 s first batch and
    /// 190 ms actor-hogging batches thereafter — "stalls at Max").
    private var batchSize = 64
    private static let batchTarget = Duration.milliseconds(6)
    /// The first chunk of every headless loop (jump, search, chunked manual
    /// step): an operation of fewer steps completes without a suspension
    /// point or an interim tick. Public so the Lab can route only longer
    /// manual steps through its cancellable owner.
    public static let headlessChunkStart = 1_024

    public init(
        rule: MachineRule,
        cells: [CellCoord: UInt8] = [:],
        heads: [Head] = [.initial],
        topology: Topology = .infinite,
        headCap: Int = 1 << 20,
        undoCapacity: Int = 1 << 24,
        detectors: DetectorOptions? = nil,
        memorySoftLimit: Int = 2 << 30,
        memoryHardLimit: Int = 4 << 30
    ) throws {
        simulator = try Simulator(
            rule: rule, cells: cells, heads: heads, topology: topology, headCap: headCap,
            undoCapacity: undoCapacity)
        simulator.attachDetectors(detectors)
        twin = nil
        self.memorySoftLimit = memorySoftLimit
        self.memoryHardLimit = memoryHardLimit
    }

    public init(
        rule: MachineRule,
        initialCondition: InitialCondition,
        topology: Topology = .infinite,
        headCap: Int = 1 << 20,
        undoCapacity: Int = 1 << 24,
        detectors: DetectorOptions? = nil,
        memorySoftLimit: Int = 2 << 30,
        memoryHardLimit: Int = 4 << 30
    ) throws {
        let resolved = try initialCondition.resolve(symbolCount: rule.symbolCount, topology: topology)
        simulator = try Simulator(
            rule: rule, cells: resolved.cells, heads: resolved.heads, topology: topology,
            headCap: headCap, undoCapacity: undoCapacity)
        simulator.attachDetectors(detectors)
        twin = nil
        self.memorySoftLimit = memorySoftLimit
        self.memoryHardLimit = memoryHardLimit
    }

    /// Capture bounds and tiles in one actor turn, including during a run.
    public func imageRegion(visible: CellRect?, pixelLimit: Int) -> (CellRect, [TileSnapshot])? {
        var bounds = simulator.stats.trackBoundingBox
        if let ink = simulator.nonBlankBoundingBox() {
            if bounds == nil { bounds = ink }
            bounds?.formUnion(CellCoord(x: ink.minX, y: ink.minY))
            bounds?.formUnion(CellCoord(x: ink.maxX, y: ink.maxY))
        }
        guard var rect = bounds else { return nil }
        if let visible {
            let x = max(rect.minX, visible.minX), y = max(rect.minY, visible.minY)
            let endX = min(rect.maxX, visible.maxX), endY = min(rect.maxY, visible.maxY)
            guard x <= endX, y <= endY else { return nil }
            rect = CellRect(minX: x, minY: y, maxX: endX, maxY: endY)
        }
        let (area, overflow) = rect.width.multipliedReportingOverflow(by: rect.height)
        guard !overflow, area <= pixelLimit else { return nil }
        return (rect, pullRegion(rect))
    }

    /// §6.4 perturbation comparison: the experiment and a copy whose initial
    /// condition additionally has `perturbedCells` applied, run in lockstep.
    /// Step-back is unavailable in this mode (QUESTIONS.md Q16).
    public init(
        rule: MachineRule,
        initialCondition: InitialCondition,
        perturbedCells: [PlacedCell],
        topology: Topology = .infinite,
        headCap: Int = 1 << 20,
        detectors: DetectorOptions? = nil,
        memorySoftLimit: Int = 2 << 30,
        memoryHardLimit: Int = 4 << 30
    ) throws {
        let pair = try TwinRun(
            rule: rule, initialCondition: initialCondition, flips: perturbedCells,
            topology: topology, headCap: headCap, detectors: detectors)
        simulator = pair.baseline
        twin = pair
        self.memorySoftLimit = memorySoftLimit
        self.memoryHardLimit = memoryHardLimit
    }

    deinit {
        runTask?.cancel()
        for (_, continuation) in subscribers { continuation.finish() }
    }

    // MARK: Observation

    private func currentTick() -> SimTick {
        SimTick(
            stepCount: simulator.stepCount,
            stats: simulator.stats,
            generation: simulator.generation,
            isDead: twin?.isDead ?? simulator.isDead,
            mode: mode,
            stepBackAvailable: twin == nil ? simulator.stepBackAvailable : 0,
            usesAlgebraicReversal: twin == nil && simulator.usesAlgebraicReversal,
            actualStepsPerSecond: mode == .idle ? 0 : measuredRate,
            memoryBytes: twin?.memoryBytes ?? simulator.memoryFootprint,
            headCap: simulator.headCap)
    }

    /// Routes stepping through the twin pair when a comparison is active.
    @discardableResult
    private func stepWorld(_ n: Int, stopOnFirstEvent: Bool = false) -> Int {
        if let twin {
            let executed = twin.step(n, stopOnFirstEvent: stopOnFirstEvent)
            pendingTwinEvents.append(contentsOf: twin.drainPerturbedEvents())
            return executed
        }
        return simulator.step(n, stopOnFirstEvent: stopOnFirstEvent)
    }

    /// §7.8 budget check; returns true when a limit demands a pause. The
    /// soft threshold pauses once per run (Q12); the hard cap pauses every
    /// time it is exceeded. Events flow to the UI through the next pull.
    private func memoryCapDemandsPause() -> Bool {
        let bytes = twin?.memoryBytes ?? simulator.memoryFootprint
        if bytes > memoryHardLimit {
            if !hardLimitAnnounced {
                hardLimitAnnounced = true
                pendingEvents.append(
                    .memoryHardLimit(
                        step: simulator.stepCount, bytes: bytes, limit: memoryHardLimit))
            }
            return true
        }
        if bytes > memorySoftLimit, !softLimitAnnounced {
            softLimitAnnounced = true
            pendingEvents.append(
                .memorySoftLimit(step: simulator.stepCount, bytes: bytes, limit: memorySoftLimit))
            return true
        }
        return false
    }

    /// Q25: true once per newly observed boundary halt (either twin).
    private func boundaryDemandsPause() -> Bool {
        let halts = simulator.boundaryHaltCount + (twin?.perturbed.boundaryHaltCount ?? 0)
        guard halts > boundaryHaltsSeen else { return false }
        boundaryHaltsSeen = halts
        return true
    }

    /// SPEC §7 halt-on-cap: true once per newly begun cap episode (either
    /// twin). Acknowledging is the same whether the episode was found by
    /// the run loop, a jump, a manual step or a search.
    private func capDemandsPause() -> Bool {
        let episodes =
            simulator.headCapEpisodeCount + (twin?.perturbed.headCapEpisodeCount ?? 0)
        guard episodes > capEpisodesSeen else { return false }
        capEpisodesSeen = episodes
        return true
    }

    /// Progress ticks, newest-wins. Seeded with the current state.
    public func ticks() -> AsyncStream<SimTick> {
        let id = nextSubscriberID
        nextSubscriberID += 1
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            subscribers[id] = continuation
            // Weak: a strong capture kept the actor (and its world) alive for
            // as long as any consumer's stream existed, so `deinit` could
            // never finish the streams it exists to finish (review F074).
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
            continuation.yield(currentTick())
        }
    }

    private func removeSubscriber(_ id: Int) {
        subscribers.removeValue(forKey: id)
    }

    private func publishTick() {
        guard !subscribers.isEmpty else { return }
        let tick = currentTick()
        for (_, continuation) in subscribers {
            continuation.yield(tick)
        }
    }

    /// World deltas since the caller's generation watermark (pass 0 for the
    /// full state), with all engine events accumulated since the last pull.
    /// The caller applies the result to a `WorldMirror` and passes back the
    /// returned generation next time — nothing is lost between pulls.
    ///
    /// `maxTiles` bounds one pull's payload; when the result `isPartial`,
    /// pull again (yielding in between) to drain the rest incrementally.
    public func pullSnapshot(since generation: UInt64, maxTiles: Int = .max) -> SimSnapshot {
        pendingEvents.append(contentsOf: simulator.drainEvents())
        defer { pendingEvents.removeAll(keepingCapacity: true) }
        return simulator.snapshot(dirtySince: generation, events: pendingEvents, limit: maxTiles)
    }

    /// Region re-materialisation for mirror-side eviction (§7.8): copies
    /// every stored region intersecting `rect`.
    public func pullRegion(_ rect: CellRect) -> [TileSnapshot] {
        simulator.snapshotRegion(rect)
    }

    /// The full world as cells + heads — §6.1's "Apply to current pattern"
    /// (a rule edit that keeps the written grid as the new run's initial
    /// condition). Costly on huge worlds; callers should size-check with
    /// `currentStats` first.
    public func exportWorld() -> (cells: [(cell: CellCoord, symbol: UInt8)], heads: [Head]) {
        (simulator.nonBlankCellsSorted(), simulator.heads)
    }

    public var currentStepCount: UInt64 { simulator.stepCount }
    public var currentStats: SimulationStats { simulator.stats }
    /// The bounding box of every non-blank cell (one pass; see
    /// `Simulator.nonBlankBoundingBox`) — the §7 exports' extent together
    /// with the track bounding box (review F180).
    public func nonBlankBoundingBox() -> CellRect? { simulator.nonBlankBoundingBox() }
    public var isDead: Bool { simulator.isDead }

    // MARK: Transport

    public func setSpeed(stepsPerSecond: Double?) {
        let previous = self.stepsPerSecond
        if let s = stepsPerSecond {
            self.stepsPerSecond = min(max(s, 1), 1e8)
        } else {
            self.stepsPerSecond = nil
        }
        // The estimate belongs to one regime: carried across a Max → 1 st/s
        // drop it reported millions of steps/s for over a minute while the
        // world advanced one step a second (post-batch review).
        if self.stepsPerSecond != previous { measuredRate = 0 }
        publishTick()
    }

    /// Starts the run loop. Refused while a headless operation holds the
    /// transport (review §1.4: a second loop would interleave with it).
    /// The run task retains the controller: an owner must `pause()` before
    /// releasing its last reference, or the run continues until a §7.8 cap
    /// (review F074 — the Lab's rebuild pauses the outgoing controller).
    public func play() {
        guard mode == .idle, !(twin?.isDead ?? simulator.isDead) else { return }
        // A deliberate resume after a cap pause re-announces if it re-hits.
        hardLimitAnnounced = false
        mode = .running
        runGeneration &+= 1
        let generation = runGeneration
        publishTick()
        runTask = Task { await runLoop(generation: generation) }
    }

    /// Stops the run loop. A headless operation is stopped by cancelling
    /// the task that awaits it, never from here.
    public func pause() {
        guard mode == .running else { return }
        mode = .idle
        runTask?.cancel()
        runTask = nil
        measuredRate = 0
        // The pause is acknowledged first; the H sample (O(changed regions))
        // follows and the tick carries nothing it changes (review F078).
        publishTick()
        twin?.recordSample()  // the H chart always ends at the current step
    }

    /// Manual stepping while idle (the ⏩ button and its multipliers) — on
    /// the same chunked, cancellable loop as a jump, so a ×100,000 press on
    /// a heavy world no longer pins the actor for minutes with nothing able
    /// to stop it (F079). Returns the steps executed: 0 when refused
    /// (running, or a headless operation in flight) or when the §7.8
    /// policy refuses the resume.
    @discardableResult
    public func step(_ n: Int) async -> Int {
        guard n > 0, beginHeadless(.jumping) else { return 0 }
        defer { endHeadless() }
        guard !memoryPolicyRefusesResume() else { return 0 }
        return Int(await advanceChunked(limit: UInt64(n)))
    }

    /// Transport step-back (§4.4/§6.3) — algebraic or undo-ring per the run,
    /// chunked like `step`. Unavailable while a comparison runs
    /// (QUESTIONS.md Q16); `.transportBusy` while another loop holds the
    /// transport.
    @discardableResult
    public func stepBack(_ n: Int) async -> (executed: Int, stoppedBy: StepBackStop?) {
        guard twin == nil else { return (0, .historyExhausted) }
        guard n > 0 else { return (0, nil) }
        guard beginHeadless(.jumping) else { return (0, .transportBusy) }
        defer { endHeadless() }
        let outcome = await rewindChunked(limit: UInt64(n))
        return (Int(outcome.executed), outcome.stoppedBy)
    }

    private func runLoop(generation: UInt64) async {
        let clock = ContinuousClock()
        // The delivered rate is measured across whole iterations — stepping
        // plus the throttle sleep — so a throttled run reports what the
        // world actually advances at, not the engine's burst inside each
        // slice (review F073: 10⁷ at a 1,000 st/s target).
        var previousStart: ContinuousClock.Instant?
        var previousExecuted = 0
        while !Task.isCancelled, mode == .running, runGeneration == generation,
            !(twin?.isDead ?? simulator.isDead)
        {
            // Throttled batches are one 60 Hz slice of the requested rate,
            // but never larger than the adaptive ~6 ms batch: a rate above
            // what the engine can sustain (the slider's top detent) must not
            // produce long batches, or the loop monopolises this actor.
            let batch: Int
            if let speed = stepsPerSecond {
                batch = max(1, min(Int(speed / 60), batchSize))
            } else {
                batch = batchSize
            }

            let start = clock.now
            let executed = stepWorld(batch)
            let elapsed = clock.now - start
            if let previousStart {
                recordRate(executed: previousExecuted, elapsed: start - previousStart)
            }
            previousStart = start
            previousExecuted = executed

            // Adapt toward the ~6 ms target (§4.3) whenever the adaptive
            // size was the binding constraint — never grow from a short
            // throttled slice, whose tiny elapsed time would balloon the
            // estimate. A throttled slice that ran LONG must still shrink
            // the cap: a requested rate above what the engine can sustain
            // (a Debug build, or detector-heavy worlds) otherwise pins the
            // actor in multi-hundred-ms slices and every transport call
            // lags behind them (author report, session 4). Once shrunk,
            // slices hit the cap, so recovery flows through the first
            // branch.
            if elapsed > .zero {
                if batch == batchSize {
                    let ratio = Self.batchTarget / elapsed
                    let next = Double(batchSize) * min(max(ratio, 0.25), 4)
                    batchSize = min(max(Int(next), 1), 1 << 24)
                } else if elapsed > Self.batchTarget {
                    let scaled = Double(batch) * (Self.batchTarget / elapsed)
                    batchSize = min(batchSize, max(1, Int(scaled)))
                }
            }
            let capPause = memoryCapDemandsPause()
            let boundaryPause = boundaryDemandsPause()
            let headCapPause = capDemandsPause()
            publishTick()
            if capPause || boundaryPause || headCapPause { break }

            if twin?.isDead ?? simulator.isDead { break }
            // ALWAYS suspend between batches: sleep off the throttle
            // remainder, or yield so queued actor work (UI pulls, transport
            // calls) is serviced — a loop with no suspension point starves
            // the actor and hangs every observer.
            var slept = false
            if let speed = stepsPerSecond {
                let period = Duration.seconds(Double(batch) / speed)
                if period > elapsed {
                    // Sliced, re-reading the speed between slices: at the
                    // 1 st/s detent a Max tick used to wait out the rest of a
                    // whole second before the first fast batch (review
                    // F076/F080). No generation guard is needed — the loop
                    // never leaves this iteration.
                    var remaining = period - elapsed
                    while remaining > .zero, !Task.isCancelled, stepsPerSecond == speed {
                        let slice = min(remaining, .milliseconds(50))
                        try? await Task.sleep(for: slice)
                        remaining -= slice
                    }
                    slept = true
                }
            }
            if !slept {
                await Task.yield()
            }
        }
        // The H chart always ends at the current step, whichever way the
        // loop stopped — a cap pause, a twin's death, a cancel (review
        // F072; pause() samples on its own path). Dedupes by step.
        twin?.recordSample()
        // Only the loop that still owns the transport settles it: a loop
        // cancelled by pause() may wind down after a newer play() or a
        // headless operation has taken the mode (review Batch 1).
        guard runGeneration == generation, mode == .running else { return }
        mode = .idle
        measuredRate = 0
        publishTick()
    }

    // MARK: Headless loops (jump, search, chunked manual steps)

    /// Pacing shared by every headless loop: ~40 ms adaptive chunks (a fixed
    /// 2²⁰-step chunk once pinned the actor for a whole jump on Debug builds
    /// or detector-heavy worlds — no pulls were served and the canvas sat
    /// blank until the jump ended, the author's "landmark chip shows a
    /// blank display"), a progress tick at the first suspension and every
    /// 100 ms after it, and the measured rate. Small start, unit-ish floor:
    /// one step can cost a millisecond in a heavy multi-head world (see
    /// `batchSize`). An operation that fits in its first chunk never
    /// suspends and never publishes an interim tick, so single steps stay
    /// exactly as cheap and quiet as before.
    private struct HeadlessPacer {
        var chunk = SimulationController.headlessChunkStart
        private var lastPublish = ContinuousClock.now - .seconds(1)

        mutating func adapt(executed: Int, elapsed: Duration) {
            guard executed > 0, elapsed > .zero else { return }
            let ratio = Duration.milliseconds(40) / elapsed
            chunk = min(max(Int(Double(executed) * min(max(ratio, 0.25), 4)), 16), 1 << 22)
        }

        /// True when a progress tick is due (immediately on first call).
        mutating func publishDue() -> Bool {
            let now = ContinuousClock.now
            guard now - lastPublish > .milliseconds(100) else { return false }
            lastPublish = now
            return true
        }
    }

    /// Claims the transport for a headless loop; false when another loop
    /// owns it. The caller `defer`s `endHeadless()`.
    private func beginHeadless(_ headless: TransportMode) -> Bool {
        guard mode == .idle else { return false }
        mode = headless
        measuredRate = 0
        return true
    }

    private func endHeadless() {
        mode = .idle
        measuredRate = 0
        publishTick()
        twin?.recordSample()
    }

    private func recordRate(executed: Int, elapsed: Duration) {
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) * 1e-18
        guard executed > 0, seconds > 0 else { return }
        let instantaneous = Double(executed) / seconds
        // Time-weighted: a sample counts for the wall time it spans (a 1 s
        // iteration at a slow detent outweighs a 6 ms one at Max), so the
        // estimate settles within a second of run time whatever the
        // iteration length — a sample-counted EMA needed ~75 one-second
        // samples to forget Max (post-batch review). First-order low-pass
        // with a 0.5 s constant, no Foundation needed.
        let weight = seconds / (seconds + 0.5)
        measuredRate = measuredRate == 0
            ? instantaneous : measuredRate + weight * (instantaneous - measuredRate)
    }

    /// §7.8: a forward headless operation (jump, search, manual step) is as
    /// deliberate a resume as play(), so a cap that has already fired is
    /// re-announced — with an event the Lab can explain — and the operation
    /// refused before stepping, instead of silently advancing one chunk
    /// (F069). Touches only the hard cap: the soft threshold pauses once
    /// per run (Q12) and is never re-armed.
    private func memoryPolicyRefusesResume() -> Bool {
        hardLimitAnnounced = false
        return memoryCapDemandsPause()
    }

    /// Steps forward up to `limit` steps in paced chunks, stopping early on
    /// cancellation, death, or a §7.8 pause. Returns the steps executed.
    /// The caller holds the mode.
    private func advanceChunked(limit: UInt64) async -> UInt64 {
        var pacer = HeadlessPacer()
        var executed: UInt64 = 0
        while executed < limit {
            if Task.isCancelled { break }
            let start = ContinuousClock.now
            let ran = stepWorld(Int(min(limit - executed, UInt64(pacer.chunk))))
            let elapsed = ContinuousClock.now - start
            executed += UInt64(ran)
            pacer.adapt(executed: ran, elapsed: elapsed)
            recordRate(executed: ran, elapsed: elapsed)
            if ran == 0 { break }  // died
            if memoryCapDemandsPause() { break }  // §7.8: stop before thrashing
            if boundaryDemandsPause() { break }  // Q25: explain the halt first
            if capDemandsPause() { break }  // §7: halt-on-cap with event
            if executed >= limit { break }
            if pacer.publishDue() { publishTick() }
            await Task.yield()
        }
        return executed
    }

    /// Rewinds up to `limit` steps in paced chunks (§4.4: algebraic runs
    /// rewind arbitrarily far, undo-ring runs while history holds), stopping
    /// early on cancellation. The caller holds the mode.
    private func rewindChunked(limit: UInt64) async -> (executed: UInt64, stoppedBy: StepBackStop?) {
        var pacer = HeadlessPacer()
        var executed: UInt64 = 0
        while executed < limit {
            if Task.isCancelled { break }
            let start = ContinuousClock.now
            let outcome = simulator.stepBack(Int(min(limit - executed, UInt64(pacer.chunk))))
            let elapsed = ContinuousClock.now - start
            executed += UInt64(outcome.executed)
            pacer.adapt(executed: outcome.executed, elapsed: elapsed)
            recordRate(executed: outcome.executed, elapsed: elapsed)
            if let stop = outcome.stoppedBy { return (executed, stop) }
            if outcome.executed == 0 { break }
            if executed >= limit { break }
            if pacer.publishDue() { publishTick() }
            await Task.yield()
        }
        return (executed, nil)
    }

    // MARK: Jump

    /// Headless, cancellable jump to an absolute step (§4.3), in either
    /// direction. Backward jumps use time reversal (§4.4): algebraic runs
    /// rewind arbitrarily far, undo-ring runs rewind while history holds,
    /// comparisons refuse (QUESTIONS.md Q16). Returns true if the target
    /// was reached (false when cancelled, dead, refused — including while
    /// another headless operation is in flight — capped, or history ran
    /// out; the run stays wherever the attempt stopped).
    public func jump(toStep target: UInt64) async -> Bool {
        pause()
        guard beginHeadless(.jumping) else { return false }
        defer { endHeadless() }
        if target < simulator.stepCount {
            guard twin == nil else { return false }
            _ = await rewindChunked(limit: simulator.stepCount - target)
            return simulator.stepCount == target
        }
        guard !memoryPolicyRefusesResume() else { return false }
        _ = await advanceChunked(limit: target - simulator.stepCount)
        return simulator.stepCount == target
    }

    // MARK: Run to next event (§6.3)

    /// Runs headless at Max until any engine or detector event fires,
    /// stopping exactly at the event's step (in a comparison, within the
    /// lockstep chunk that holds a perturbed-twin event). Detector events
    /// require detectors to be attached. The outcome says why it stopped.
    public func runToNextEvent(maxSteps: UInt64 = 1 << 30) async -> SearchOutcome {
        pause()
        guard mode == .idle else { return .refused }
        guard !(twin?.isDead ?? simulator.isDead) else { return .dead }
        guard beginHeadless(.searching) else { return .refused }
        defer { endHeadless() }
        guard !memoryPolicyRefusesResume() else { return .memoryCap }
        // Events raised before the search — by the run loop or a manual
        // step, not yet pulled — are not the search's event: carry them to
        // the next pull rather than stopping on them (F070).
        pendingEvents.append(contentsOf: simulator.drainEvents())
        var pacer = HeadlessPacer()
        // Counted from what the search itself executes, so no out-of-band
        // movement of the step counter can ever underflow it (F137).
        var executed: UInt64 = 0
        var outcome = SearchOutcome.budgetExhausted
        while executed < maxSteps {
            if Task.isCancelled { outcome = .cancelled; break }
            // Twin events are judged per chunk, against a count taken with
            // no suspension in between: a comparison pull may legitimately
            // drain the twin queue at any yield (F071).
            let twinBefore = pendingTwinEvents.count
            let start = ContinuousClock.now
            let ran = stepWorld(
                Int(min(maxSteps - executed, UInt64(pacer.chunk))), stopOnFirstEvent: true)
            let elapsed = ContinuousClock.now - start
            executed += UInt64(ran)
            pacer.adapt(executed: ran, elapsed: elapsed)
            recordRate(executed: ran, elapsed: elapsed)
            let fresh = simulator.drainEvents()
            if !fresh.isEmpty {
                pendingEvents.append(contentsOf: fresh)
                // A boundary halt or cap episode the search surfaces is
                // acknowledged here, or the next run would pause again one
                // batch in to "explain" it (post-batch review of Q25).
                _ = boundaryDemandsPause()
                _ = capDemandsPause()
                outcome = .found
                break
            }
            if pendingTwinEvents.count > twinBefore {
                _ = boundaryDemandsPause()
                _ = capDemandsPause()
                outcome = .found
                break
            }
            if ran == 0 { outcome = .dead; break }  // a frozen twin pair
            if memoryCapDemandsPause() { outcome = .memoryCap; break }
            if executed >= maxSteps { break }
            if pacer.publishDue() { publishTick() }
            await Task.yield()
        }
        return outcome
    }

    // MARK: Measures & detector readouts (§4.5, §6.4)

    /// Block entropies over the track bounding box — on-demand (§4.5).
    /// `maxTiles` (plane) and `maxCells` (torus) are the Lab's valves (nil
    /// past them, F066); Survey passes none.
    public func blockEntropy(maxTiles: Int = .max, maxCells: Int = .max) -> BlockEntropyReadout? {
        simulator.blockEntropy(maxTiles: maxTiles, maxCells: maxCells)
    }

    /// Allocated regions in the world — what the Lab sizes its on-demand
    /// measures against on the plane (a torus is one region here; its
    /// measures are sized by area).
    public var worldTileCount: Int { simulator.gridFootprint.tileCount }

    /// Box-counting dimension of the track set — on-demand (§4.5).
    /// `maxCells` is the Lab's torus valve.
    public func boxCountingDimension(maxCells: Int = .max) -> BoxDimensionReadout? {
        simulator.boxCountingDimension(maxCells: maxCells)
    }

    /// The growth series recorded so far (empty without detectors).
    public func growthSeries() -> [GrowthSample] {
        simulator.growthSeries
    }

    /// Detector state snapshot; nil when detectors are not attached.
    public func detectorReadout() -> DetectorReadout? {
        simulator.detectorReadout
    }

    /// Attaches or detaches detectors mid-run (the Measure tab's toggle).
    /// Attaching rebaselines from the current track; the pose ring and
    /// growth series restart from the current step.
    /// Trail-age overlay (§5.2): allocate or free the engine's age planes.
    public func setTrailAges(enabled: Bool) {
        simulator.setTrailAges(enabled: enabled)
        publishTick()
    }

    public func setDetectors(_ options: DetectorOptions?) {
        simulator.attachDetectors(options)
        if let twin {
            twin.perturbed.attachDetectors(options)
        }
        publishTick()
    }

    /// §9's window probe: the symbol census of the (2r+1)² window around
    /// `centre`, or around the first live head when `centre` is nil (the
    /// origin if no head is live). Cheap enough to refresh while running.
    public func windowCensus(centre: CellCoord?, radius: Int) -> WindowCensus {
        let c = centre ?? simulator.heads.first?.position ?? CellCoord(x: 0, y: 0)
        return simulator.windowCensus(centre: c, radius: radius)
    }

    /// §7 Exports: the world as §4.6 pattern text (capped; see
    /// `Simulator.patternText`).
    public func exportPatternText(maxCells: Int = 1 << 22) throws -> String {
        try simulator.patternText(maxCells: maxCells)
    }

    /// The canonical state digest (QUESTIONS.md Q3) — the acceptance-E
    /// step-back round-trip check reads this in the Measure tab.
    public func digest() -> UInt64 {
        simulator.digest()
    }

    // MARK: Save point (document format v3, QUESTIONS.md Q29)

    /// What a document records at Save, read in ONE actor hop so the step,
    /// the digest and the serialized state describe the same world — a
    /// queued manual step could land between two hops.
    public struct SavePoint: Sendable {
        public let step: UInt64
        /// `Simulator.digest()` at `step`; nil past `digestCellValve`
        /// non-blank cells (the digest walks every cell).
        public let digest: UInt64?
        /// The cap in force (the writer's, in a restored world).
        public let headCap: Int
        /// Cap episodes so far: the cap shaped the run once this is non-zero.
        public let capEpisodes: Int
        /// The cap-episode latch: a cap episode is open at `step` and the
        /// writer has announced it. Not part of the checkpoint's frozen
        /// byte formats, so a document carries it beside the checkpoint
        /// and hands it to `Simulator.restoreCheckpoint(from:capAnnounced:)`
        /// — a restored run then announces exactly what the writer would
        /// (v3 review: deriving it from the population lost the first
        /// announcement of a population filled by a successful spawn).
        public let capAnnounced: Bool
        /// The engine checkpoint; nil when its estimated size exceeds
        /// `checkpointByteValve` (the reader then re-runs to `step`).
        public let checkpoint: Data?
    }

    /// Drain events before calling (the Lab does): an undrained queue is
    /// not part of a checkpoint.
    public func savePoint(digestCellValve: Int, checkpointByteValve: Int) throws -> SavePoint {
        let cells = simulator.stats.nonBlankCellCount
        let digest = cells <= digestCellValve ? simulator.digest() : nil
        let checkpoint =
            simulator.checkpointByteEstimate <= checkpointByteValve
            ? try simulator.checkpointData() : nil
        return SavePoint(
            step: simulator.stepCount, digest: digest, headCap: simulator.headCap,
            capEpisodes: simulator.headCapEpisodeCount, capAnnounced: simulator.capAnnounced,
            checkpoint: checkpoint)
    }

    /// A controller continuing a simulator built elsewhere — a document's
    /// restored state, validated by the caller against the document (rule,
    /// topology, step, cap). Detectors re-attach and re-prime; the undo
    /// ring is the simulator's own.
    public init(
        adopting simulator: sending Simulator,
        detectors: DetectorOptions? = nil,
        memorySoftLimit: Int = 2 << 30,
        memoryHardLimit: Int = 4 << 30
    ) {
        simulator.attachDetectors(detectors)
        self.simulator = simulator
        twin = nil
        self.memorySoftLimit = memorySoftLimit
        self.memoryHardLimit = memoryHardLimit
    }

    /// A controller continuing a serialized world — a document's saved
    /// state. Detectors re-attach and re-prime, the undo ring starts empty,
    /// and the head cap is the writer's (Checkpoint.swift); `capAnnounced`
    /// is the writer's latch when the caller has it (`SavePoint`).
    public init(
        restoring checkpoint: Data,
        undoCapacity: Int = 1 << 24,
        capAnnounced: Bool? = nil,
        detectors: DetectorOptions? = nil,
        memorySoftLimit: Int = 2 << 30,
        memoryHardLimit: Int = 4 << 30
    ) throws {
        simulator = try Simulator.restoreCheckpoint(
            from: checkpoint, undoCapacity: undoCapacity, capAnnounced: capAnnounced)
        simulator.attachDetectors(detectors)
        twin = nil
        self.memorySoftLimit = memorySoftLimit
        self.memoryHardLimit = memoryHardLimit
    }

    /// The §5.2 Truchet principal contour through the home cell, walked on
    /// the current grid (call while paused).
    public func truchetContour(maxArcs: Int = 1 << 16) -> TruchetContour? {
        simulator.truchetContour(maxArcs: maxArcs)
    }

    /// §6.2 pencil edits (only meaningful at step 0 — QUESTIONS.md Q15).
    public func editCells(_ edits: [PlacedCell]) throws {
        try simulator.editCells(
            edits.map { (cell: CellCoord(x: $0.x, y: $0.y), symbol: $0.symbol) })
        publishTick()
    }

    // MARK: Comparison (§6.4 TwinRun)

    public struct ComparisonUpdate: Sendable {
        public let hammingSeries: [HammingSample]
        public let currentDistance: Int
        public let differenceTiles: [DifferenceTile]
        public let twinHeads: [Head]
        public let twinEvents: [SimulationEvent]
        public let twinIsDead: Bool
        /// The step at which a twin died and the comparison ended (F057);
        /// the readouts are frozen at the last lockstep sample.
        public let endedAtStep: UInt64?
        /// False once a death left the survivor ahead of the dead twin.
        public let inLockstep: Bool
    }

    public var comparisonActive: Bool { twin != nil }

    /// Pulls the comparison state for the Measure tab and difference view.
    /// `includeDifferenceTiles` costs O(allocated cells) — pass false when
    /// the difference view is hidden. nil when no comparison is active.
    public func pullComparison(includeDifferenceTiles: Bool) -> ComparisonUpdate? {
        guard let twin else { return nil }
        pendingTwinEvents.append(contentsOf: twin.drainPerturbedEvents())
        defer { pendingTwinEvents.removeAll(keepingCapacity: true) }
        return ComparisonUpdate(
            hammingSeries: twin.hammingSeries,
            currentDistance: twin.hammingSeries.last?.distance ?? 0,
            differenceTiles: includeDifferenceTiles ? twin.differenceTiles() : [],
            twinHeads: twin.perturbed.heads,
            twinEvents: pendingTwinEvents,
            twinIsDead: twin.perturbed.isDead,
            endedAtStep: twin.endedAtStep,
            inLockstep: twin.inLockstep)
    }
}
