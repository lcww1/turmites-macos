import Testing
import TurmiteCore

/// Coverage for the §4.3 run-loop actor and the WorldMirror pull contract:
/// deterministic paths only (manual stepping, jumps, pull integrity) —
/// free-running timing is exercised lightly.
@Suite struct ControllerTests {
    @Test func ticksAndPullDeliverState() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        let stream = await controller.ticks()
        var iterator = stream.makeAsyncIterator()

        // Seed tick: current state at step 0.
        let seed = try #require(await iterator.next())
        #expect(seed.stepCount == 0)
        #expect(!seed.isRunning && !seed.isDead)
        #expect(seed.usesAlgebraicReversal)

        await controller.step(12)
        var mirror = WorldMirror()
        mirror.apply(await controller.pullSnapshot(since: mirror.generation))
        #expect(mirror.stepCount == 12)
        #expect(mirror.stats.stepCount == 12)
        #expect(mirror.heads.count == 1)
        #expect(!mirror.tiles.isEmpty, "the run dirtied at least the origin tile")
        // A255938(12) = 8 non-blank cells.
        #expect(mirror.stats.nonBlankCellCount == 8)
    }

    /// The watermark round trip loses nothing, however rarely the consumer
    /// pulls: the mirror ends bit-identical to the simulator's grid.
    @Test func infrequentPullsLoseNoDeltas() async throws {
        let controller = try SimulationController(rule: ruleString("RRLL"))
        var mirror = WorldMirror()
        for _ in 0..<7 {
            await controller.step(3_000)  // many batches between pulls
            mirror.apply(await controller.pullSnapshot(since: mirror.generation))
        }
        let truth = try Simulator(rule: ruleString("RRLL"))
        truth.step(21_000)
        for (cell, symbol) in truth.nonBlankCellsSorted() {
            #expect(mirror.symbol(at: cell) == symbol, "cell \(cell)")
        }
        #expect(mirror.stats == truth.stats)
        #expect(mirror.heads == truth.heads)
        // Track plane travelled with the tiles.
        #expect(mirror.isTracked(at: cell(0, 0)))
    }

    @Test func pullDeliversEventsExactlyOnce() async throws {
        let controller = try SimulationController(rule: RuleTableCodec.parse("Rb1 H"))
        await controller.step(50)  // dies on step 5
        let first = await controller.pullSnapshot(since: 0)
        #expect(
            first.events.contains { if case .simulationDied = $0 { return true } else { return false } })
        let second = await controller.pullSnapshot(since: first.generation)
        #expect(second.events.isEmpty, "events are delivered exactly once")
        #expect(await controller.isDead)
    }

    @Test func stepBackThroughController() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        await controller.step(1_000)
        let back = await controller.stepBack(400)
        #expect(back == (400, nil))
        #expect(await controller.currentStepCount == 600)
        var mirror = WorldMirror()
        mirror.apply(await controller.pullSnapshot(since: 0))
        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(600)
        for (cell, symbol) in truth.nonBlankCellsSorted() {
            #expect(mirror.symbol(at: cell) == symbol)
        }
    }

    @Test func jumpTravelsBothDirections() async throws {
        // M4: backward jumps land via time reversal (§4.4). An algebraic
        // (reversible) run rewinds arbitrarily far and re-runs forward
        // deterministically.
        let controller = try SimulationController(rule: ruleString("RL"))
        #expect(await controller.jump(toStep: 10_000))
        #expect(await controller.currentStepCount == 10_000)
        #expect(await controller.jump(toStep: 184))
        #expect(await controller.currentStepCount == 184)
        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(184)
        #expect(await controller.digest() == truth.digest())
        #expect(await controller.jump(toStep: 500))
        truth.step(316)
        #expect(await controller.digest() == truth.digest())
    }

    @Test func backwardJumpStopsAtUndoHistory() async throws {
        // Non-reversible rules rewind only as far as the undo ring holds,
        // then refuse politely (the run stays where the rewind stopped).
        let spiral = try RuleTableCodec.parse("Lb1 Fa2 / Rb1 Rb1")
        let controller = try SimulationController(rule: spiral, undoCapacity: 1_000)
        await controller.step(5_000)
        #expect(await !controller.jump(toStep: 0))
        #expect(await controller.currentStepCount == 4_000)
        let truth = try Simulator(rule: spiral)
        truth.step(4_000)
        #expect(await controller.digest() == truth.digest())
    }

    @Test func jumpStopsWhenSimulationDies() async throws {
        // All-halt rule: dies on step 1.
        let controller = try SimulationController(rule: RuleTableCodec.parse("H H"))
        #expect(await controller.jump(toStep: 100) == false)
        #expect(await controller.currentStepCount == 1)
        #expect(await controller.isDead)
    }

    /// Regression: a throttle ABOVE the engine's sustainable rate (the
    /// slider's top detent) once produced batches with no suspension point,
    /// starving the actor — observers hung forever. The actor must stay
    /// responsive at any speed setting.
    @Test(.timeLimit(.minutes(1)))
    func unsustainableThrottleKeepsActorResponsive() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        await controller.setSpeed(stepsPerSecond: 1e8)
        await controller.play()

        // While running flat out, actor calls must keep being serviced and
        // progress must be visible through them.
        var last: UInt64 = 0
        var advanced = 0
        for _ in 0..<40 {
            let now = await controller.currentStepCount
            if now > last { advanced += 1 }
            last = now
            _ = await controller.pullSnapshot(since: 0, maxTiles: 1)
            try await Task.sleep(for: .milliseconds(25))
        }
        await controller.pause()
        #expect(advanced >= 10, "step count kept advancing while pulls were serviced")
        #expect(last > 1_000_000, "the run actually made engine-speed progress")
    }

    @Test func playAndPauseRunTheSimulator() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        await controller.play()
        // Poll until the free-running loop has made progress.
        for _ in 0..<200 {
            if await controller.currentStepCount > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.pause()
        let count = await controller.currentStepCount
        #expect(count > 0, "free-running loop advanced the simulation")
        try await Task.sleep(for: .milliseconds(30))
        #expect(await controller.currentStepCount == count, "paused loop stays put")
    }

    /// Paginated pulls (maxTiles) drain a large backlog in bounded slices
    /// and converge on exactly the full state — a stalled consumer is never
    /// handed one unbounded gulp.
    @Test func paginatedPullsDrainToFullState() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        // Many small batches → many distinct tile generations to split on.
        for _ in 0..<300 {
            await controller.step(300)
        }
        var mirror = WorldMirror()
        var pulls = 0
        var sawPartial = false
        var lastWatermark: UInt64 = 0
        while true {
            let snapshot = await controller.pullSnapshot(since: mirror.generation, maxTiles: 3)
            mirror.apply(snapshot)
            pulls += 1
            #expect(snapshot.generation >= lastWatermark, "watermark is monotone")
            lastWatermark = snapshot.generation
            if snapshot.isPartial {
                sawPartial = true
            } else {
                break
            }
            #expect(pulls < 10_000, "drain terminates")
        }
        #expect(sawPartial, "the backlog actually paginated")
        #expect(pulls > 1)

        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(90_000)
        for (cell, symbol) in truth.nonBlankCellsSorted() {
            #expect(mirror.symbol(at: cell) == symbol)
        }
        #expect(mirror.stats == truth.stats)

        // Once drained, the next pull is empty and complete.
        let after = await controller.pullSnapshot(since: mirror.generation, maxTiles: 3)
        #expect(after.dirtyTiles.isEmpty && !after.isPartial)
    }

    /// snapshotRegion returns exactly the stored regions intersecting the
    /// rect, with payloads identical to the full snapshot's.
    @Test func regionQueriesMatchFullState() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        await controller.step(15_000)
        var full = WorldMirror()
        full.apply(await controller.pullSnapshot(since: 0))

        let rect = CellRect(minX: -40, minY: -40, maxX: 20, maxY: 20)
        let region = await controller.pullRegion(rect)
        #expect(!region.isEmpty)
        for tile in region {
            #expect(
                tile.origin.x <= rect.maxX && tile.origin.x + 64 > rect.minX
                    && tile.origin.y <= rect.maxY && tile.origin.y + 64 > rect.minY,
                "tile \(tile.origin) intersects the rect")
            #expect(full.tiles[tile.origin] == tile, "payload matches full snapshot")
        }
        // Every stored tile intersecting the rect is present.
        let expected = full.tiles.keys.filter {
            $0.x <= rect.maxX && $0.x + 64 > rect.minX
                && $0.y <= rect.maxY && $0.y + 64 > rect.minY
        }
        #expect(Set(region.map(\.origin)) == Set(expected))
    }

    /// §7.8 mirror-side memory bounding: evict far payloads, then
    /// re-materialise them from the engine and land bit-identical.
    @Test func mirrorEvictionAndReinsertRoundTrip() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        await controller.step(30_000)
        var mirror = WorldMirror()
        mirror.apply(await controller.pullSnapshot(since: 0))
        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(30_000)

        let before = mirror.tiles.count
        #expect(before > 8)
        mirror.evictPayloads(keepingNearest: cell(0, 0), maximumTiles: 4)
        #expect(mirror.tiles.count == 4)
        #expect(mirror.evictedOrigins.count == before - 4)

        // Evicted areas read blank locally but are flagged for refetch.
        let world = truth.stats.trackBoundingBox!
        #expect(mirror.hasEvictedTiles(in: world))

        let refetched = await controller.pullRegion(world)
        mirror.reinsert(refetched)
        #expect(mirror.evictedOrigins.isEmpty)
        #expect(Set(mirror.lastDirtyOrigins) == Set(refetched.map(\.origin)))
        for (cell, symbol) in truth.nonBlankCellsSorted() {
            #expect(mirror.symbol(at: cell) == symbol)
        }
    }

    /// §7.8 memory budgets (author-revised, Q12): the soft threshold
    /// auto-pauses once; a deliberate resume runs on to the hard cap, which
    /// pauses persistently — never crash.
    @Test func memoryLimitsPauseAtSoftThenCapAtHard() async throws {
        // ~4.7 KB per tile: soft 40 KB trips within the first jump chunk;
        // hard 6 MB trips a couple of chunks later.
        let controller = try SimulationController(
            rule: ruleString("RL"), memorySoftLimit: 40_000, memoryHardLimit: 6_000_000)

        // First jump stops at the soft threshold with its event.
        #expect(await !controller.jump(toStep: 50_000_000), "soft threshold stops the run")
        let pausedAt = await controller.currentStepCount
        #expect(pausedAt > 0)
        let first = (await controller.pullSnapshot(since: 0)).events
        #expect(
            first.contains { if case .memorySoftLimit = $0 { return true } else { return false } })
        #expect(
            !first.contains { if case .memoryHardLimit = $0 { return true } else { return false } })

        // A deliberate resume continues (soft fires once) until the hard cap.
        #expect(await !controller.jump(toStep: 50_000_000), "hard cap stops the resumed run")
        #expect(await controller.currentStepCount > pausedAt, "the resume made progress")
        let generation = (await controller.pullSnapshot(since: 0)).events
        #expect(
            generation.contains { if case .memoryHardLimit = $0 { return true } else { return false } })
        #expect(
            !generation.contains { if case .memorySoftLimit = $0 { return true } else { return false } },
            "the soft threshold pauses only once per run")
        #expect(await !controller.isRunning)
    }

    /// F013: the §7.8 policy sees the undo ring's bytes. A two-head RL run
    /// records a general record per step (~230 B); its grid is a few
    /// hundred KB, so a 2 MB soft threshold is reached by the ring alone.
    /// F073: at a throttled rate the published rate is the DELIVERED rate
    /// (steps per wall second, sleep included), not the engine's burst
    /// inside each 1/60 s slice — a 1,000 st/s target used to read ~10⁷.
    @Test(.timeLimit(.minutes(2)))
    func throttledRunReportsTheDeliveredRate() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        await controller.setSpeed(stepsPerSecond: 1_000)
        let stream = await controller.ticks()
        let started = ContinuousClock.now
        await controller.play()
        // Read the newest tick until a running one carries a rate and the
        // run has advanced a while (the stream keeps only the newest tick,
        // so a starved reader must not wait for pause()'s idle tick). The
        // parallel debug run starves the loop for tens of seconds before
        // its first iteration (measured: 48 s behind the full-scale suites,
        // the play tick arriving at once and the next with the rate still
        // unmeasured), so the reader waits the starvation out — unstarved,
        // the rate arrives within a few slices; the time limit backstops a
        // stream that never ticks.
        var reported: Double?
        var stepped: UInt64 = 0
        for await tick in stream {
            if tick.mode == .running, tick.actualStepsPerSecond > 0 {
                reported = tick.actualStepsPerSecond
                stepped = tick.stepCount
            }
            if reported != nil, tick.stepCount >= 500 { break }
            if ContinuousClock.now - started > .seconds(90) { break }
        }
        let elapsed = ContinuousClock.now - started
        await controller.pause()
        let last = try #require(reported, "a running tick carried a rate")
        // The parallel test run starves the actor's thread unpredictably,
        // so the delivered rate itself can sit below 1,000 here; what must
        // hold is that the REPORTED rate tracks what was delivered (the
        // burst figure was ~10⁷ regardless).
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) * 1e-18
        let delivered = Double(stepped) / max(seconds, 0.001)
        #expect(last < max(delivered * 10, 5_000), "reported \(last) vs delivered ≈ \(delivered)")
        #expect(delivered < 4_000, "throttled: \(stepped) steps in \(seconds) s")
    }

    /// F076/F080: a speed change (here: to Max) wakes a loop sleeping at
    /// the 1 st/s detent within a slice, not after the whole second. The
    /// claim is progress before the old loop's wake-up at 1 s after play.
    /// A poll that itself overran (the parallel run starving this thread)
    /// makes the timing inconclusive; then only the eventual progress at
    /// Max is required — asserting the 1,000-step mark in that branch too
    /// failed one debug run in four (post-batch review).
    @Test(.timeLimit(.minutes(2)))
    func speedChangeWakesASleepingThrottledLoop() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        await controller.setSpeed(stepsPerSecond: 1)
        let armed = ContinuousClock.now
        await controller.play()
        try await Task.sleep(for: .milliseconds(150))
        var starved = ContinuousClock.now - armed > .milliseconds(450)
        let before = await controller.currentStepCount
        #expect(before <= 2 || starved, "1 st/s: \(before) steps by \(ContinuousClock.now - armed)")
        await controller.setSpeed(stepsPerSecond: nil)
        // The old loop slept out the whole 1 s period from its first
        // iteration (no progress before armed + 1 s); the sliced sleep
        // wakes within 50 ms of the switch.
        var reached = before
        while reached <= before, ContinuousClock.now - armed < .milliseconds(900) {
            let pollStart = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(20))
            if ContinuousClock.now - pollStart > .milliseconds(150) { starved = true }
            reached = await controller.currentStepCount
        }
        let woke = ContinuousClock.now - armed
        if starved {
            // Inconclusive timing: wait the starvation out, then require
            // only that the loop left its sleep and ran on at Max.
            let deadline = ContinuousClock.now + .seconds(60)
            while reached <= before, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
                reached = await controller.currentStepCount
            }
        }
        await controller.pause()
        if !starved {
            #expect(
                reached > before,
                "Max took effect within the slice: \(reached &- before) steps by \(woke) after play (the old loop woke at 1 s)")
        } else {
            #expect(reached > before, "the loop ran on at Max: \(reached) (timing inconclusive, thread starved)")
        }
    }

    /// F072: a run loop that stops on its own (a memory cap here) records
    /// the twin's final Hamming sample, so the H chart ends at the step the
    /// transport shows — pause() was the only path that did.
    @Test(.timeLimit(.minutes(1)))
    func selfStoppingRunRecordsTheFinalHammingSample() async throws {
        let controller = try SimulationController(
            rule: ruleString("RL"), initialCondition: .blank,
            perturbedCells: [PlacedCell(x: 1, y: 0, symbol: 1)],
            memorySoftLimit: 60_000, memoryHardLimit: 6_000_000)
        let stream = await controller.ticks()
        await controller.play()
        for await tick in stream where tick.mode == .idle && tick.stepCount > 0 { break }
        let step = await controller.currentStepCount
        let update = try #require(await controller.pullComparison(includeDifferenceTiles: false))
        #expect(update.hammingSeries.last?.step == step, "the chart ends at the current step")
        #expect(
            update.hammingSeries.last?.distance == update.currentDistance)
    }

    /// F087: comparison mode through the controller — the Q16 refusals,
    /// the twin event drain, a halting twin, detectors reaching the twin,
    /// and an exhausted search budget.
    @Test func comparisonModeThroughTheController() async throws {
        let controller = try SimulationController(
            rule: ruleString("RL"), initialCondition: .blank,
            perturbedCells: [PlacedCell(x: 1, y: 0, symbol: 1)])
        #expect(await controller.step(10) == 10)
        #expect(await controller.stepBack(1) == (0, .historyExhausted), "Q16: no step-back in a comparison")
        #expect(await !controller.jump(toStep: 0), "a backward jump is refused")
        #expect(await controller.currentStepCount == 10)
        // Without detectors a search can only exhaust its budget.
        #expect(await controller.runToNextEvent(maxSteps: 10) == .budgetExhausted)
        #expect(await controller.currentStepCount == 20)
        // Detectors attach to BOTH twins: the twin's own step-184 symmetry
        // (the flip breaks RL's lockstep symmetry only later) arrives as a
        // twin event, drained exactly once.
        await controller.setDetectors(.standard)
        _ = await controller.jump(toStep: 500)
        let first = try #require(await controller.pullComparison(includeDifferenceTiles: true))
        #expect(!first.twinEvents.isEmpty, "the perturbed twin raised events")
        #expect(
            first.twinEvents.contains { if case .symmetryDetected = $0 { return true } else { return false } })
        let second = try #require(await controller.pullComparison(includeDifferenceTiles: false))
        #expect(second.twinEvents.isEmpty, "drained once")
        #expect(!first.twinIsDead)
        #expect(first.differenceTiles.count > 0, "the flip diverged the worlds")

        // A twin that halts ends the comparison at its death step.
        let halting = try SimulationController(
            rule: RuleTableCodec.parse("Rb1 H"), initialCondition: .blank,
            perturbedCells: [PlacedCell(x: 0, y: 0, symbol: 1)])
        #expect(await halting.step(10) < 10)
        let dead = try #require(await halting.pullComparison(includeDifferenceTiles: false))
        #expect(dead.twinIsDead)
        #expect(dead.endedAtStep == 1, "the twin read the flipped cell and halted at step 1")
    }

    @Test func undoRingBytesCountTowardTheMemoryPolicy() async throws {
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(2, 0), direction: .south, state: 1),
        ]
        let controller = try SimulationController(
            rule: ruleString("RL"), heads: heads, memorySoftLimit: 2_000_000,
            memoryHardLimit: 1 << 40)
        #expect(await !controller.jump(toStep: 5_000_000), "the ring trips the soft threshold")
        let step = await controller.currentStepCount
        #expect(step > 1_000 && step < 200_000, "\(step)")
        let snapshot = await controller.pullSnapshot(since: 0)
        let event = snapshot.events.first { if case .memorySoftLimit = $0 { return true } else { return false } }
        #expect(event != nil)
        if case .memorySoftLimit(_, let bytes, _)? = event {
            #expect(bytes > 2_000_000)
            #expect(bytes > snapshot.dirtyTiles.count * 5_000 * 2, "the grid alone is far smaller")
        }
        // Reversal-free runs report their grid only.
        let algebraic = try SimulationController(rule: ruleString("RL"))
        await algebraic.step(10_000)
        let tick = await algebraic.ticks().first { _ in true }
        #expect((tick?.memoryBytes ?? 0) < 1_000_000)
    }

    /// F008: a torus publishes edge-clipped 64×64 blocks, dirty ones only,
    /// and the mirror indexes every block — interior and clipped — exactly.
    @Test func torusSnapshotsAreBlockwise() async throws {
        let topology = Topology.torus(width: 200, height: 200)
        let controller = try SimulationController(rule: ruleString("RL"), topology: topology)
        await controller.step(20_000)
        var mirror = WorldMirror()
        let full = await controller.pullSnapshot(since: 0)
        mirror.apply(full)
        #expect(full.dirtyTiles.allSatisfy { $0.width <= 64 && $0.height <= 64 })
        #expect(full.dirtyTiles.contains { $0.width == 8 || $0.height == 8 }, "the 200-wide edge blocks are 8 cells")
        #expect(full.dirtyTiles.count <= 16)
        await controller.step(1)
        let delta = await controller.pullSnapshot(since: mirror.generation)
        #expect(delta.dirtyTiles.count >= 1 && delta.dirtyTiles.count <= 2, "one step dirties at most two blocks")
        mirror.apply(delta)
        let truth = try Simulator(rule: ruleString("RL"), topology: topology)
        truth.step(20_001)
        var truthMirror = WorldMirror()
        truthMirror.apply(truth.snapshot(dirtySince: 0))
        for y in Int32(0)..<200 {
            for x in Int32(0)..<200 {
                #expect(mirror.symbol(at: cell(x, y)) == truth.symbol(at: cell(x, y)), "\(x),\(y)")
                #expect(mirror.isTracked(at: cell(x, y)) == truthMirror.isTracked(at: cell(x, y)), "\(x),\(y)")
            }
        }
        #expect(mirror.heads == truth.heads)
        // Region re-materialisation hands back blocks, too.
        let region = await controller.pullRegion(CellRect(minX: 190, minY: 190, maxX: 199, maxY: 199))
        #expect(region.count == 4, "the rect straddles four blocks: \(region.map(\.origin))")
        #expect(region.contains { $0.origin == cell(192, 192) && $0.width == 8 && $0.height == 8 })
    }

    /// F077: the dirty list serves the consumer whose watermark is at or
    /// past its floor; anyone behind it — a second consumer, a full pull —
    /// still gets every tile through the full scan, and a run that nobody
    /// pulls for a long time overflows the list harmlessly.
    @Test func everyWatermarkSeesEveryDirtyTile() async throws {
        let controller = try SimulationController(rule: ruleString("RRLL"))
        var a = WorldMirror(), b = WorldMirror()
        await controller.step(5_000)
        a.apply(await controller.pullSnapshot(since: a.generation))
        await controller.step(5_000)
        b.apply(await controller.pullSnapshot(since: 0))  // behind the floor: full scan
        await controller.step(5_000)
        a.apply(await controller.pullSnapshot(since: a.generation))
        b.apply(await controller.pullSnapshot(since: b.generation))
        let truth = try Simulator(rule: ruleString("RRLL"))
        truth.step(15_000)
        for (cell, symbol) in truth.nonBlankCellsSorted() {
            #expect(a.symbol(at: cell) == symbol, "a \(cell)")
            #expect(b.symbol(at: cell) == symbol, "b \(cell)")
        }
        #expect(a.tiles.count == b.tiles.count)
    }

    @Test func dirtyListOverflowFallsBackToTheFullScan() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        var consumer = WorldMirror()
        consumer.apply(simulator.snapshot(dirtySince: 0))
        // Many generations without a pull: well past the list's cap.
        for _ in 0..<300_000 { simulator.step(1) }
        consumer.apply(simulator.snapshot(dirtySince: consumer.generation))
        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(300_000)
        for (cell, symbol) in truth.nonBlankCellsSorted() {
            #expect(consumer.symbol(at: cell) == symbol, "\(cell)")
        }
        #expect(consumer.tiles.count == simulator.gridFootprint.tileCount)
    }

    /// The torus publishes its grid as blocks; the mirror indexes into them
    /// correctly (a small torus is a single clipped block).
    @Test func torusMirror() async throws {
        let controller = try SimulationController(
            rule: ruleString("RL"), topology: .torus(width: 20, height: 12))
        await controller.step(500)
        var mirror = WorldMirror()
        mirror.apply(await controller.pullSnapshot(since: 0))
        let truth = try Simulator(rule: ruleString("RL"), topology: .torus(width: 20, height: 12))
        truth.step(500)
        for y in Int32(0)..<12 {
            for x in Int32(0)..<20 {
                #expect(mirror.symbol(at: cell(x, y)) == truth.symbol(at: cell(x, y)))
            }
        }
    }

    // MARK: Transport mode (review fix phase, Batch 1 — report §1.4)

    /// Polls until the actor reports `mode` (the headless loops publish and
    /// yield after every ~40 ms chunk), failing the test if it never does.
    private func waitForMode(_ controller: SimulationController, _ mode: TransportMode)
        async throws
    {
        for _ in 0..<10_000 {
            if await controller.mode == mode { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the controller never reported \(mode)")
    }

    /// F068/F137: while a jump is in flight, play/step/step-back/jump/search
    /// are refused outright — no second stepping loop can ever interleave.
    /// The target is unreachable, so the refusals cannot race the jump's
    /// completion (post-batch review); cancelling then proves no orphaned
    /// loop was ever started and no refused call touched the world.
    @Test(.timeLimit(.minutes(1)))
    func transportIsRefusedDuringJump() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        let jump = Task { await controller.jump(toStep: 1 << 40) }
        try await waitForMode(controller, .jumping)

        await controller.play()
        #expect(await controller.mode == .jumping, "play() is refused while jumping")
        #expect(await !controller.isRunning)
        #expect(await controller.step(10) == 0, "step() is refused while jumping")
        #expect(await controller.stepBack(10) == (0, .transportBusy))
        #expect(await !controller.jump(toStep: 5), "a second jump is refused, not interleaved")
        #expect(await controller.runToNextEvent(maxSteps: 10) == .refused)
        #expect(await controller.mode == .jumping, "still the original owner")

        jump.cancel()
        #expect(await !jump.value, "cancelled short of its target")
        #expect(await controller.mode == .idle)
        let stopped = await controller.currentStepCount
        #expect(stopped >= UInt64(SimulationController.headlessChunkStart), "the jump itself advanced")
        try await Task.sleep(for: .milliseconds(50))
        #expect(await controller.currentStepCount == stopped, "no orphaned loop keeps stepping")
        // The deterministic step-`stopped` world: the refused backward jump
        // never rewound it.
        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(Int(stopped))
        #expect(await controller.digest() == truth.digest())
    }

    /// F068/F137/F124: the same refusals during a run-to-event search (an
    /// unreachable budget, so nothing races), then a clean cancel.
    @Test(.timeLimit(.minutes(1)))
    func transportIsRefusedDuringSearch() async throws {
        // No detectors, a rule that never halts: only the budget could end it.
        let controller = try SimulationController(rule: ruleString("RL"))
        let search = Task { await controller.runToNextEvent(maxSteps: 1 << 40) }
        try await waitForMode(controller, .searching)

        await controller.play()
        #expect(await controller.mode == .searching, "play() is refused while searching")
        #expect(await !controller.isRunning)
        #expect(await controller.step(10) == 0)
        #expect(await controller.stepBack(10) == (0, .transportBusy))
        #expect(await !controller.jump(toStep: 5))
        #expect(await controller.mode == .searching, "still the original owner")

        search.cancel()
        #expect(await search.value == .cancelled)
        #expect(await controller.mode == .idle)
        let stopped = await controller.currentStepCount
        #expect(stopped >= UInt64(SimulationController.headlessChunkStart))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await controller.currentStepCount == stopped, "no orphaned loop keeps stepping")
    }

    /// One owner may chain a jump and a step-back (Learn's `step:` +
    /// `stepBack:` round trip in ch04): the pair lands exactly.
    @Test func oneOwnerChainsJumpThenStepBack() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        #expect(await controller.jump(toStep: 472))
        #expect(await controller.stepBack(288) == (288, nil))
        #expect(await controller.currentStepCount == 184)
        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(184)
        #expect(await controller.digest() == truth.digest())
    }

    /// Stale loops never clobber the mode: a cancelled run loop winding down
    /// after a quick pause/play must not reset a newer run (or a jump) to
    /// idle behind its back.
    @Test(.timeLimit(.minutes(1)))
    func rapidPlayPauseKeepsModeCoherent() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        for _ in 0..<20 {
            await controller.play()
            await controller.pause()
        }
        await controller.play()
        try await Task.sleep(for: .milliseconds(150))
        #expect(await controller.mode == .running, "the newest run owns the mode")
        #expect(await controller.currentStepCount > 0)
        await controller.pause()
        #expect(await controller.mode == .idle)
        let paused = await controller.currentStepCount
        try await Task.sleep(for: .milliseconds(50))
        #expect(await controller.currentStepCount == paused, "no orphaned loop keeps stepping")
    }

    /// F258: ticks published during a search or a jump carry the headless
    /// mode and a measured rate; the final tick settles to idle at rate 0.
    @Test(.timeLimit(.minutes(1)))
    func headlessTicksCarryModeAndRate() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))

        // The collector is cancelled after a wall-clock bound: a settle tick
        // that never arrives (or lands on another step) must fail the test
        // with the ticks seen, never hang the runner — `.timeLimit` cancels
        // the test's own task, but `await task.value` on the collector would
        // wait forever if no further tick arrives.
        func collect(until step: UInt64) async -> Task<[SimTick], Never> {
            let stream = await controller.ticks()
            let collector = Task {
                var seen: [SimTick] = []
                for await tick in stream {
                    seen.append(tick)
                    if tick.mode == .idle, tick.stepCount == step { break }
                }
                return seen
            }
            Task {
                try? await Task.sleep(for: .seconds(30))
                collector.cancel()
            }
            return collector
        }

        let budget: UInt64 = 2_000_000
        let searchTicks = await collect(until: budget)
        #expect(await controller.runToNextEvent(maxSteps: budget) == .budgetExhausted)
        #expect(
            await controller.currentStepCount == budget,
            "the budget counts the steps the search itself executed (F137)")
        let searching = await searchTicks.value.filter { $0.mode == .searching }
        #expect(!searching.isEmpty, "progress ticks report the searching mode")
        #expect(searching.allSatisfy { !$0.isRunning && $0.actualStepsPerSecond > 0 })
        let settled = try #require(await searchTicks.value.last)
        #expect(settled.mode == .idle && settled.actualStepsPerSecond == 0)

        let target = budget * 2
        let jumpTicks = await collect(until: target)
        #expect(await controller.jump(toStep: target))
        #expect(await controller.currentStepCount == target, "an uncontended jump lands exactly")
        let jumping = await jumpTicks.value.filter { $0.mode == .jumping }
        #expect(!jumping.isEmpty, "progress ticks report the jumping mode")
        #expect(jumping.allSatisfy { !$0.isRunning && $0.actualStepsPerSecond > 0 })
        let landed = try #require(await jumpTicks.value.last)
        #expect(landed.mode == .idle && landed.actualStepsPerSecond == 0 && landed.stepCount == target)
    }

    /// F070: events raised before the search (and not yet pulled — the Lab's
    /// throttled pulls routinely leave a batch undrained) are not the
    /// search's event. They are preserved for the next pull, not lost.
    @Test func searchIgnoresEventsRaisedBeforeItStarted() async throws {
        // Rule R spins in a 4-cycle: the bounded-cycle detector announces it
        // once and nothing else ever fires.
        let controller = try SimulationController(rule: ruleString("R"), detectors: .standard)
        await controller.step(200)
        let budget: UInt64 = 1 << 18
        #expect(
            await controller.runToNextEvent(maxSteps: budget) == .budgetExhausted,
            "a stale event does not end the search")
        #expect(await controller.currentStepCount == 200 + budget)
        let events = (await controller.pullSnapshot(since: 0)).events
        #expect(
            events.contains { if case .boundedCycleDetected = $0 { return true } else { return false } },
            "the stale event still reaches the next pull")
    }

    /// F071: perturbed-twin events are detected per chunk, so the Lab's
    /// comparison pulls draining the twin queue mid-search cannot hide a
    /// later twin event from the search.
    @Test(.timeLimit(.minutes(2)))
    func searchFindsTwinEventsAfterAMidSearchDrain() async throws {
        // "Fa1 H": heads go straight, write nothing, halt on a 1. Fifty heads
        // march north in parallel columns. Only the perturbed twin holds a 1
        // next to head 0 (halts at step 2) and far up column 1 (head 1 halts
        // thousands of steps later); the baseline never raises an event.
        let rule = try RuleTableCodec.parse("Fa1 H")
        let heads = (0..<50).map { i in
            Head(id: UInt32(i), position: CellCoord(x: Int32(i), y: 0), direction: .north, state: 1)
        }
        let far: Int32 = 6_000
        let controller = try SimulationController(
            rule: rule, initialCondition: InitialCondition(heads: heads),
            perturbedCells: [
                PlacedCell(x: 0, y: 1, symbol: 1), PlacedCell(x: 0, y: -1, symbol: 1),
                PlacedCell(x: 1, y: far, symbol: 1), PlacedCell(x: 1, y: -far, symbol: 1),
            ])
        await controller.step(10)  // head 0's halt now sits undrained in the twin queue
        let search = Task { await controller.runToNextEvent(maxSteps: 30_000) }
        try await waitForMode(controller, .searching)
        // The Lab's data refresh drains the twin queue at ~10 Hz during a search.
        let drained = try #require(await controller.pullComparison(includeDifferenceTiles: false))
        #expect(
            drained.twinEvents.contains {
                if case .headHalted(id: 0, step: 2, cause: _) = $0 { return true } else { return false }
            })
        let stepAtDrain = await controller.currentStepCount

        #expect(await search.value == .found)
        let update = try #require(await controller.pullComparison(includeDifferenceTiles: false))
        let haltStep = try #require(
            update.twinEvents.compactMap { event -> UInt64? in
                if case .headHalted(id: 1, let step, cause: _) = event { return step } else { return nil }
            }.first, "the twin's later halt ends the search")
        #expect(stepAtDrain < haltStep, "precondition: the drain landed before the twin's event")
        let stopped = await controller.currentStepCount
        #expect(
            stopped >= haltStep && stopped <= haltStep + 1_000,
            "the lockstep search stops within the sample chunk holding the twin's event")
        #expect(await controller.mode == .idle)
    }

    /// F069: once the hard cap has fired, a later jump, search or big manual
    /// step is a deliberate resume — it re-announces the cap with an event
    /// the Lab can explain and refuses before stepping, instead of silently
    /// advancing one chunk.
    @Test func headlessTransportReAnnouncesTheHardCap() async throws {
        let controller = try SimulationController(
            rule: ruleString("RL"), memorySoftLimit: 40_000, memoryHardLimit: 6_000_000)
        #expect(await !controller.jump(toStep: 50_000_000), "soft threshold")
        #expect(await !controller.jump(toStep: 50_000_000), "hard cap")
        _ = await controller.pullSnapshot(since: 0)
        let capped = await controller.currentStepCount

        #expect(await !controller.jump(toStep: 50_000_000))
        #expect(await controller.currentStepCount == capped, "no silent one-chunk advance")
        let afterJump = (await controller.pullSnapshot(since: 0)).events
        #expect(afterJump.contains { if case .memoryHardLimit = $0 { return true } else { return false } })

        #expect(await controller.runToNextEvent() == .memoryCap)
        #expect(await controller.currentStepCount == capped)
        let afterSearch = (await controller.pullSnapshot(since: 0)).events
        #expect(afterSearch.contains { if case .memoryHardLimit = $0 { return true } else { return false } })

        #expect(await controller.step(100_000) == 0)
        #expect(await controller.currentStepCount == capped)
        let afterStep = (await controller.pullSnapshot(since: 0)).events
        #expect(afterStep.contains { if case .memoryHardLimit = $0 { return true } else { return false } })
        #expect(await controller.mode == .idle)
    }

    /// Q25: a head reaching the edge of the representable grid pauses the
    /// run (and ends a jump) so the halt can be explained, while the
    /// surviving heads can be resumed deliberately.
    @Test(.timeLimit(.minutes(1)))
    func boundaryHaltPausesTheRunAndStopsAJump() async throws {
        let rule = try RuleTableCodec.parse("Fb1 Fb1")
        let heads = [
            Head(id: 0, position: CellCoord(x: Int32.max - 500, y: 0), direction: .east, state: 1),
            Head(id: 1, position: CellCoord(x: 0, y: 0), direction: .north, state: 1),
        ]
        let controller = try SimulationController(rule: rule, heads: heads)
        await controller.play()
        for _ in 0..<800 {
            if await !controller.isRunning { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await !controller.isRunning, "the run auto-pauses when a head reaches the edge")
        #expect(await controller.currentStepCount >= 501)
        let events = (await controller.pullSnapshot(since: 0)).events
        #expect(events.contains(.headHalted(id: 0, step: 501, cause: .coordinateLimit)))
        #expect(await controller.step(10) == 10, "a deliberate resume continues with the survivor")

        let fresh = try SimulationController(rule: rule, heads: heads)
        #expect(await !fresh.jump(toStep: 5_000), "the jump stops at the end of the chunk holding the halt")
        let stopped = await fresh.currentStepCount
        #expect(stopped >= 501 && stopped < 5_000)
        let jumpEvents = (await fresh.pullSnapshot(since: 0)).events
        #expect(jumpEvents.contains(.headHalted(id: 0, step: 501, cause: .coordinateLimit)))
    }

    /// Post-batch review: a boundary halt that run-to-event surfaced is
    /// acknowledged there, so the next run or step does not stop one batch
    /// in to "explain" an event the user has already seen.
    @Test func boundaryHaltFoundBySearchDoesNotStopTheNextStep() async throws {
        let rule = try RuleTableCodec.parse("Fb1 Fb1")
        let heads = [
            Head(id: 0, position: CellCoord(x: Int32.max - 500, y: 0), direction: .east, state: 1),
            Head(id: 1, position: CellCoord(x: 0, y: 0), direction: .north, state: 1),
        ]
        let controller = try SimulationController(rule: rule, heads: heads)
        #expect(await controller.runToNextEvent() == .found)
        #expect(await controller.currentStepCount == 501)
        let events = (await controller.pullSnapshot(since: 0)).events
        #expect(events.contains(.headHalted(id: 0, step: 501, cause: .coordinateLimit)))
        #expect(await controller.step(5_000) == 5_000, "a multi-chunk step runs to completion")
        #expect(await controller.currentStepCount == 5_501)
    }

    /// F079: manual steps run through the same chunked loop as jumps — exact
    /// in both directions, cancellable between chunks, refused while running.
    @Test(.timeLimit(.minutes(1)))
    func manualStepsAreChunkedCancellableAndExact() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        #expect(await controller.step(50_000) == 50_000)
        let truth = try Simulator(rule: ruleString("RL"))
        truth.step(50_000)
        #expect(await controller.digest() == truth.digest(), "a multi-chunk step lands exactly")
        #expect(await controller.stepBack(49_000) == (49_000, nil))
        let early = try Simulator(rule: ruleString("RL"))
        early.step(1_000)
        #expect(await controller.digest() == early.digest(), "a multi-chunk step-back lands exactly")

        let big = Task { await controller.step(100_000_000) }
        try await waitForMode(controller, .jumping)
        big.cancel()
        let executed = await big.value
        #expect(executed > 0 && executed < 100_000_000, "cancelled between chunks")
        #expect(await controller.currentStepCount == 1_000 + UInt64(executed))
        #expect(await controller.mode == .idle)

        await controller.play()
        #expect(await controller.step(10) == 0, "refused while running")
        #expect(await controller.stepBack(10) == (0, .transportBusy))
        await controller.pause()
        #expect(await controller.mode == .idle)
    }

    // MARK: Document format v3 (QUESTIONS.md Q29)

    /// The save point reads step, digest, cap and state in one hop; a
    /// restoring controller stands at the saved step with the saved world
    /// and continues bit-identically.
    @Test func savePointIsOneHopAndRestores() async throws {
        let controller = try SimulationController(rule: ruleString("RL"))
        #expect(await controller.jump(toStep: 11_200))
        let point = try await controller.savePoint(digestCellValve: 1 << 23, checkpointByteValve: 64 << 20)
        let fresh = try Simulator(rule: ruleString("RL"))
        fresh.step(11_200)
        #expect(point.step == 11_200 && point.digest == fresh.digest())
        #expect(point.headCap == 1 << 20 && point.capEpisodes == 0 && !point.capAnnounced)
        let blob = try #require(point.checkpoint)
        let restored = try SimulationController(restoring: blob, capAnnounced: point.capAnnounced)
        #expect(await restored.currentStepCount == 11_200)
        #expect(await restored.digest() == fresh.digest())
        #expect(await restored.jump(toStep: 11_300))
        fresh.step(100)
        #expect(await restored.digest() == fresh.digest())
        // Valves: no digest, no state, the step regardless.
        let valved = try await controller.savePoint(digestCellValve: 0, checkpointByteValve: 0)
        #expect(valved.step == 11_200 && valved.digest == nil && valved.checkpoint == nil)
    }

    /// A spawn rule's trajectory depends on the cap: the restored world
    /// continues under the writer's cap, bit-identically, and a different
    /// cap is a different world.
    @Test func restoringControllerContinuesUnderTheWritersCap() async throws {
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        let initial = InitialCondition(
            components: [
                .randomRegion(
                    RandomRegion(
                        rect: CellRect(minX: -8, minY: -8, maxX: 8, maxY: 8),
                        weights: [0.6, 0.4], seed: 11))
            ],
            heads: [.initial])
        let straight = try Simulator(rule: rule, initialCondition: initial, headCap: 64)
        straight.step(3_000)
        let interrupted = try Simulator(rule: rule, initialCondition: initial, headCap: 64)
        interrupted.step(2_000)
        let restored = try SimulationController(restoring: try interrupted.checkpointData())
        #expect(await restored.jump(toStep: 3_000))
        #expect(await restored.digest() == straight.digest())
        let other = try Simulator(rule: rule, initialCondition: initial, headCap: 128)
        other.step(3_000)
        #expect(other.digest() != straight.digest())
    }
}
