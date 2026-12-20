import Testing
import TurmiteCore
import TurmiteTestSupport

/// SPEC.md §11.5 — time reversal round trips.
///
/// The round-trip contract is on the digest (grid + heads + step count,
/// QUESTIONS.md Q2/Q3). The ring path additionally restores track bits and
/// the visited count; monotone stats stay high-water on the algebraic path,
/// and the bounding box is high-water under both.
@Suite struct ReversalTests {
    static var roundTripSteps: Int {
        #if DEBUG
            5_000
        #else
            50_000
        #endif
    }

    /// Round trip for every reversible preset rule, algebraic path.
    @Test func reversiblePresetsRoundTrip() throws {
        for text in ["RL", "LR", "R", "RRLL", "RRLR", "RF", "RRF"] {
            let sim = try Simulator(rule: ruleString(text))
            #expect(sim.usesAlgebraicReversal, "\(text) reverses algebraically")
            let initialDigest = sim.digest()

            sim.step(Self.roundTripSteps)
            let midDigest = sim.digest()
            let midVisited = sim.stats.distinctCellsVisited

            let back = sim.stepBack(Self.roundTripSteps)
            #expect(back.executed == Self.roundTripSteps && back.stoppedBy == nil, "\(text)")
            #expect(sim.digest() == initialDigest, "round trip of \(text) is bit-identical")
            #expect(sim.stepCount == 0)
            #expect(sim.heads == [.initial])

            // Forward again: same trajectory, and monotone stats settle at
            // their high-water marks (Q2).
            sim.step(Self.roundTripSteps)
            #expect(sim.digest() == midDigest, "forward replay of \(text)")
            #expect(sim.stats.distinctCellsVisited == midVisited)
        }
    }

    /// Algebraic reversal handles multi-state bijective tables and torus
    /// topology too.
    @Test func reversibleTablesRoundTrip() throws {
        var rng = SplitMix64(seed: 0xBAC2)
        let constraints = RandomRuleConstraints(
            stateRange: 2...4, symbolRange: 2...6, reversibleOnly: true)
        for i in 0..<10 {
            let rule = MachineRule.random(constraints: constraints, using: &rng)!
            let topology: Topology = i % 2 == 0 ? .infinite : .torus(width: 16, height: 12)
            let sim = try Simulator(rule: rule, topology: topology)
            #expect(sim.usesAlgebraicReversal)
            let start = sim.digest()
            sim.step(20_000)
            let back = sim.stepBack(20_000)
            #expect(back == (20_000, nil), "table #\(i)")
            #expect(sim.digest() == start, "table #\(i)")
        }
    }

    /// Stepping back past step 0 politely refuses.
    @Test func atStepZeroRefusal() throws {
        let sim = try Simulator(rule: ruleString("RL"))
        #expect(sim.stepBackAvailable == 0)
        let refused = sim.stepBack(5)
        #expect(refused == (0, .atStepZero))
        sim.step(3)
        let partial = sim.stepBack(10)
        #expect(partial == (3, .atStepZero))
        #expect(sim.stepCount == 0)
    }

    /// A non-reversible table takes the undo-ring path and restores
    /// everything, including track bits and the visited count.
    @Test func undoRingPathForNonReversibleTable() throws {
        let rule = try RuleTableCodec.parse("Rb1 Rb1")  // write map not injective
        let sim = try Simulator(rule: rule)
        #expect(!sim.usesAlgebraicReversal)
        let initialDigest = sim.digest()
        let initialStats = sim.stats

        sim.step(10_000)
        #expect(sim.stepBackAvailable == 10_000)
        let back = sim.stepBack(10_000)
        #expect(back == (10_000, nil))
        #expect(sim.digest() == initialDigest)

        let restored = sim.stats
        #expect(restored.stepCount == 0)
        #expect(restored.distinctCellsVisited == initialStats.distinctCellsVisited)
        #expect(restored.nonBlankCellCounts == initialStats.nonBlankCellCounts)
        #expect(restored.haltedHeadCount == 0 && restored.spawnedHeadCount == 0)
    }

    /// Step-back beyond the retained ring refuses with the right cause.
    @Test func refusalBeyondRing() throws {
        let rule = try RuleTableCodec.parse("Rb1 Rb1")
        let sim = try Simulator(rule: rule, undoCapacity: 1_000)
        sim.step(5_000)
        #expect(sim.stepBackAvailable == 1_000)

        // A twin stepped forward to 4,000 provides the expected state.
        let twin = try Simulator(rule: rule)
        twin.step(4_000)

        let back = sim.stepBack(2_000)
        #expect(back == (1_000, .historyExhausted))
        #expect(sim.stepCount == 4_000)
        #expect(sim.digest() == twin.digest(), "landed exactly at step 4,000")
    }

    /// The ring's chunked storage (M6 author report: the previous doubling
    /// buffer re-copied itself at 1M/2M/4M/8M records — periodic stalls at
    /// Max on every non-reversible table rule). Crosses several 64K-entry
    /// block boundaries forward and back, and recycles front blocks under
    /// eviction with a capacity that is not a block multiple.
    /// F013: the ring is bounded in bytes as well as in cost units, so the
    /// hidden history can never outgrow the §7.8 budget it is counted in.
    @Test func undoRingByteBudgetEvictsTheOldest() throws {
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(2, 0), direction: .south, state: 1),
        ]
        let budgeted = try Simulator(
            rule: ruleString("RL"), heads: heads, undoCapacity: 1 << 24, undoByteBudget: 100_000)
        budgeted.step(10_000)
        #expect(budgeted.stepBackAvailable < 10_000)
        #expect(budgeted.stepBackAvailable > 100)
        #expect(budgeted.memoryFootprint <= budgeted.gridFootprint.bytes + 100_000 + 1_024)
        #expect(budgeted.memoryFootprint > budgeted.gridFootprint.bytes)
        let digest = budgeted.digest()
        _ = budgeted.stepBack(100)
        budgeted.step(100)
        #expect(budgeted.digest() == digest)
    }

    @Test func undoRingCrossesBlockBoundaries() throws {
        let rule = try RuleTableCodec.parse("Rb1 Rb1")
        let sim = try Simulator(rule: rule)
        let initialDigest = sim.digest()
        sim.step(200_000)
        #expect(sim.stepBackAvailable == 200_000)
        #expect(sim.stepBack(200_000) == (200_000, nil))
        #expect(sim.digest() == initialDigest)

        let bounded = try Simulator(rule: rule, undoCapacity: 100_000)
        bounded.step(300_000)  // evicts 200,000 records: three blocks recycled
        #expect(bounded.stepBackAvailable == 100_000)
        let twin = try Simulator(rule: rule)
        twin.step(200_000)
        #expect(bounded.stepBack(150_000) == (100_000, .historyExhausted))
        #expect(bounded.stepCount == 200_000)
        #expect(bounded.digest() == twin.digest())
        // Forward again after partial undo reuses the recycled block.
        bounded.step(70_000)
        #expect(bounded.stepBackAvailable == 70_000)
        twin.step(70_000)
        #expect(bounded.digest() == twin.digest())
    }

    /// Multi-head undo round trip (§11.5), including spawns and halts, with
    /// forward determinism after the round trip.
    @Test func multiHeadUndoRoundTrip() throws {
        // Spawning + halting turmite; heads multiply and die along the way.
        let rule = try RuleTableCodec.parse("Rb1[L2] Fa2 / Lb2 H")
        let sim = try Simulator(rule: rule, headCap: 32)
        let initialDigest = sim.digest()
        let initialStats = sim.stats

        // This colony spawns, halts, and eventually dies out entirely — all
        // of which the ring must undo. Use however many steps actually ran.
        let ran = sim.step(200)
        #expect(ran > 0)
        let midDigest = sim.digest()
        let midStats = sim.stats

        let back = sim.stepBack(ran)
        #expect(back == (ran, nil))
        #expect(sim.digest() == initialDigest)
        let restored = sim.stats
        #expect(restored.liveHeadCount == 1)
        #expect(restored.haltedHeadCount == 0 && restored.spawnedHeadCount == 0)
        #expect(restored.distinctCellsVisited == initialStats.distinctCellsVisited)
        #expect(restored.nonBlankCellCounts == initialStats.nonBlankCellCounts)

        // Determinism after undo: replay reproduces the same world and ids.
        sim.step(200)
        #expect(sim.digest() == midDigest)
        #expect(sim.stats.liveHeadCount == midStats.liveHeadCount)
        #expect(sim.stats.spawnedHeadCount == midStats.spawnedHeadCount)
    }

    /// Two-head reversible-rule run still uses the ring (algebraic reversal
    /// is single-head only, §4.4) and round-trips exactly.
    @Test func multiHeadReversibleRuleUsesRing() throws {
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(3, 1), direction: .south, state: 1),
        ]
        let sim = try Simulator(rule: ruleString("RL"), heads: heads)
        #expect(!sim.usesAlgebraicReversal)
        let start = sim.digest()
        sim.step(2_000)
        let back = sim.stepBack(2_000)
        #expect(back == (2_000, nil))
        #expect(sim.digest() == start)
    }

    /// Undo through simulation death revives the halted head.
    @Test func undoThroughDeath() throws {
        let rule = try RuleTableCodec.parse("Rb1 H")
        let sim = try Simulator(rule: rule)
        sim.step(100)
        #expect(sim.isDead)
        let deathStep = sim.stepCount

        let back = sim.stepBack(1)
        #expect(back == (1, nil))
        #expect(sim.heads.count == 1, "the halted head is revived")
        #expect(sim.stepCount == deathStep - 1)

        // Replay dies at the same step.
        sim.step(100)
        #expect(sim.isDead && sim.stepCount == deathStep)
    }

    /// F086: undelivered events from undone steps never happened — the
    /// step-back purges them, and the replay re-fires exactly one set.
    @Test func stepBackPurgesUndeliveredEventsFromUndoneSteps() throws {
        let sim = try Simulator(rule: RuleTableCodec.parse("Rb1 H"))
        sim.step(100)
        #expect(sim.isDead && sim.stepCount == 5)
        sim.stepBack(1)
        #expect(sim.drainEvents().isEmpty, "the death's events were purged")
        sim.step(100)
        #expect(
            sim.drainEvents()
                == [.headHalted(id: 0, step: 5, cause: .haltAction), .simulationDied(step: 5)])
        // Detector events on the ring path: only the undone steps' events
        // go, and the replay (track restored exactly) re-fires the same set.
        let spiral = try Simulator(rule: RuleText.detect("Lb1 Fa2 / Rb1 Rb1").rule)
        spiral.attachDetectors(.standard)
        spiral.step(600)
        let firstPass = spiral.drainEvents()
        #expect(!firstPass.isEmpty)
        // An uninterrupted run is the baseline the rewound world must equal
        // cell for cell (the digest) once replayed.
        let straight = try Simulator(rule: RuleText.detect("Lb1 Fa2 / Rb1 Rb1").rule)
        straight.attachDetectors(.standard)
        straight.step(600)
        _ = straight.drainEvents()
        // Rewind with the events still pending: everything past 300 is purged.
        let again = try Simulator(rule: RuleText.detect("Lb1 Fa2 / Rb1 Rb1").rule)
        again.attachDetectors(.standard)
        again.step(600)
        again.stepBack(300)
        let kept = again.drainEvents()
        #expect(kept.allSatisfy { Self.step(of: $0) <= 300 }, "\(kept)")
        #expect(kept == firstPass.filter { Self.step(of: $0) <= 300 })
        again.step(300)
        let replayed = again.drainEvents()
        #expect(replayed == firstPass.filter { Self.step(of: $0) > 300 }, "\(replayed)")
        #expect(again.digest() == straight.digest(), "the replayed world equals the uninterrupted run")
    }

    private static func step(of event: SimulationEvent) -> UInt64 {
        switch event {
        case .headHalted(_, let step, _), .simulationDied(let step), .headCapReached(let step, _),
            .headIDsExhausted(let step), .memorySoftLimit(let step, _, _),
            .memoryHardLimit(let step, _, _), .highwayDetected(let step, _, _, _),
            .highwayBroken(let step, _, _), .boundedCycleDetected(let step, _, _),
            .boundedCycleBroken(let step, _, _), .symmetryDetected(let step, _):
            step
        }
    }

    /// F093: §11.5's "every reversible preset" — the shipped roster itself,
    /// from each preset's own initial condition, instead of a hand list of
    /// seven rules (the Wikipedia ants' K = 9…12 tables and the Gale book's
    /// pattern starts were uncovered).
    @Test(.enabled(if: PresetFixtures.available)) func everyReversiblePresetRoundTrips() throws {
        var checked = 0
        for preset in try PresetFixtures.load() {
            let rule = try RuleText.detect(preset.rule).rule
            guard rule.isReversible else { continue }
            let sim = try Simulator(
                rule: rule, initialCondition: preset.initial ?? .blank,
                topology: preset.topology ?? .infinite)
            let steps = min(Self.roundTripSteps, 20_000)
            let start = sim.digest()
            sim.step(steps)
            let mid = sim.digest()
            let back = sim.stepBack(steps)
            #expect(back.executed == steps && back.stoppedBy == nil, "\(preset.id)")
            #expect(sim.digest() == start, "\(preset.id): round trip is bit-identical")
            sim.step(steps)
            #expect(sim.digest() == mid, "\(preset.id): replay")
            if sim.heads.count == 1 {
                #expect(sim.usesAlgebraicReversal, "\(preset.id): single-head reversible runs algebraically")
            }
            checked += 1
        }
        #expect(checked >= 20, "the roster's reversible presets were all exercised (\(checked))")
    }

    /// Partial step-back midway through a run lands on the exact
    /// intermediate configuration (forward-back-forward consistency).
    @Test func partialBackAndReplay() throws {
        let sim = try Simulator(rule: ruleString("RRLL"))
        sim.step(30_000)
        let at30k = sim.digest()
        sim.stepBack(12_345)
        let twin = try Simulator(rule: ruleString("RRLL"))
        twin.step(30_000 - 12_345)
        #expect(sim.digest() == twin.digest(), "landed on the exact earlier configuration")
        sim.step(12_345)
        #expect(sim.digest() == at30k, "replay returns to the turnaround point")
    }
}
