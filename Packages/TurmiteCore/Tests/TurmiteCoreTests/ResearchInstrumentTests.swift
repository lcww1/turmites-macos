import Foundation
import Testing
@_spi(Testing) import TurmiteCore

/// Fix phase Batch 3 (report §8, "engine correctness for the research
/// instrument"): the pins that make the engine's answers trustworthy on
/// tori, at a halt, at the head cap, in a comparison and in a survey. Each
/// test names the review id it closes.
@Suite struct ResearchInstrumentTests {
    // MARK: Initial conditions (F006, F273, F276)

    /// F006: on a torus two unwrapped initial cells can land on one torus
    /// cell; the survivor is the one later in pattern reading order (lowest
    /// row, then rightmost) on every implementation — never the per-process
    /// Dictionary order.
    @Test func torusInitialCellCollisionsResolveInReadingOrder() throws {
        let cells: [CellCoord: UInt8] = [cell(0, 0): 1, cell(3, 0): 2, cell(1, 4): 3]
        // (3, 0) wraps onto (0, 0) and is later in reading order: 2 wins.
        // (1, 4) wraps onto (1, 1) with no collision.
        for sim in TestImplementations.all(
            rule: ruleString("RRLL"), cells: cells, topology: .torus(width: 3, height: 3))
        {
            #expect(sim.symbol(at: cell(0, 0)) == 2, "\(type(of: sim).implementationName)")
            #expect(sim.symbol(at: cell(1, 1)) == 3, "\(type(of: sim).implementationName)")
        }
        // A row collision: (0, 2) and (0, 5) share a column on a 3-high
        // torus; (0, 2) is the lower row, so it is read later and wins.
        let rows: [CellCoord: UInt8] = [cell(0, 2): 1, cell(0, 5): 2]
        for sim in TestImplementations.all(
            rule: ruleString("RRLL"), cells: rows, topology: .torus(width: 3, height: 3))
        {
            #expect(sim.symbol(at: cell(0, 2)) == 1, "\(type(of: sim).implementationName)")
        }
        // An overhanging random region resolves to one digest, build after
        // build, and the engine's symbol counts agree with the grid.
        let condition = InitialCondition(components: [
            .randomRegion(
                RandomRegion(
                    rect: CellRect(minX: -32, minY: -32, maxX: 32, maxY: 32),
                    weights: [1, 1, 1, 1], seed: 11))
        ])
        let a = try Simulator(
            rule: ruleString("RRLL"), initialCondition: condition,
            topology: .torus(width: 16, height: 16))
        let b = try Simulator(
            rule: ruleString("RRLL"), initialCondition: condition,
            topology: .torus(width: 16, height: 16))
        #expect(a.digest() == b.digest())
        var counted = [Int](repeating: 0, count: 4)
        for y in Int32(0)..<16 {
            for x in Int32(0)..<16 { counted[Int(a.symbol(at: cell(x, y)))] += 1 }
        }
        #expect(Array(a.stats.nonBlankCellCounts.dropFirst()) == Array(counted.dropFirst()))
    }

    /// F273 (pinned reading): a pattern with no head line starts with §2.5's
    /// default head — so a halted world's export re-imports with one head at
    /// the origin and every exported cell intact. The format has no
    /// head-less world; the doc comment and learn-format.md say so.
    @Test func haltedWorldExportReimportsWithTheDefaultHead() throws {
        let rule = try RuleTableCodec.parse("Rb1 H")
        let simulator = try Simulator(rule: rule)
        simulator.step(50)
        #expect(simulator.isDead && simulator.stepCount == 5)
        let text = try simulator.patternText()
        #expect(!text.contains("head "), "a dead world exports no head line")
        let resolved = try InitialCondition(components: [.pattern(text)]).resolve(symbolCount: 2)
        #expect(resolved.heads == [.initial])
        #expect(resolved.cells.count == 4)
        for (cell, symbol) in simulator.nonBlankCellsSorted() {
            #expect(resolved.cells[cell] == symbol)
        }
    }

    /// F276 (pinned reading): a pattern layer contributes only its non-blank
    /// cells — its `.` cells are transparent, never erasers — while `.cells`
    /// and `.randomRegion` layers can erase with symbol 0.
    @Test func patternBlanksAreTransparentOverEarlierLayers() throws {
        let region = InitialComponent.randomRegion(
            RandomRegion(rect: CellRect(minX: 0, minY: 0, maxX: 1, maxY: 1), weights: [0, 1], seed: 7))
        let pattern = InitialComponent.pattern("turmite-pattern v1\nanchor 0 1\n\n.b\nb.\n")
        let over = try InitialCondition(components: [region, pattern]).resolve(symbolCount: 2)
        #expect(over.cells.count == 4, "the region's cells survive under the pattern's blanks")
        #expect(over.cells.values.allSatisfy { $0 == 1 })
        let under = try InitialCondition(components: [pattern, region]).resolve(symbolCount: 2)
        #expect(under.cells.count == 4)
        // A drawn blank does erase.
        let erased = try InitialCondition(components: [
            region, .cells([PlacedCell(x: 0, y: 0, symbol: 0)]),
        ]).resolve(symbolCount: 2)
        #expect(erased.cells.count == 3 && erased.cells[cell(0, 0)] == nil)
    }

    // MARK: Block entropy (F056)

    /// Naive 2×2 patch entropy over the whole track bounding box — the
    /// definition the tile-wise enumeration must reproduce exactly.
    private func naivePatchEntropy(_ simulator: Simulator) -> Double? {
        guard let bbox = simulator.stats.trackBoundingBox else { return nil }
        let patchW = bbox.width - 1, patchH = bbox.height - 1
        guard patchW > 0, patchH > 0 else { return 0 }
        var counts: [UInt32: Int] = [:]
        for y in bbox.minY..<bbox.maxY {
            for x in bbox.minX..<bbox.maxX {
                let key =
                    UInt32(simulator.symbol(at: cell(x, y)))
                    | UInt32(simulator.symbol(at: cell(x + 1, y))) << 8
                    | UInt32(simulator.symbol(at: cell(x, y + 1))) << 16
                    | UInt32(simulator.symbol(at: cell(x + 1, y + 1))) << 24
                counts[key, default: 0] += 1
            }
        }
        let total = Double(patchW * patchH)
        var s = 0.0
        for count in counts.values {
            let p = Double(count) / total
            s -= p * log2(p)
        }
        return s / 4
    }

    /// F056: a staircase of tiles — two diagonally adjacent allocated tiles
    /// whose shared neighbour is unallocated — used to count the strip-end
    /// origins between them twice. Both diagonal orientations, against the
    /// naive definition.
    @Test func patchEntropyMatchesTheNaiveScanOnATileStaircase() throws {
        // Up-right staircase: tiles (1,1) and (2,0) allocated, (1,0) not;
        // one non-blank cell at the shared corner.
        let upRight = try Simulator(rule: ruleString("RRLL"))
        upRight._markTrackForTesting([cell(64, 64), cell(191, 63), cell(130, 20)])
        try upRight.editCells([(cell: cell(127, 64), symbol: 1)])
        let a = try #require(upRight.blockEntropy())
        #expect(abs(a.patchEntropy - (try #require(naivePatchEntropy(upRight)))) < 1e-12)

        // Up-left staircase: tiles (1,1) and (0,2) allocated, (0,1) not.
        let upLeft = try Simulator(rule: ruleString("RRLL"))
        upLeft._markTrackForTesting([cell(64, 64), cell(0, 191), cell(20, 130)])
        try upLeft.editCells([(cell: cell(64, 127), symbol: 1)])
        let b = try #require(upLeft.blockEntropy())
        #expect(abs(b.patchEntropy - (try #require(naivePatchEntropy(upLeft)))) < 1e-12)

        // A real run keeps agreeing (RLR's blob reaches the configuration).
        let run = try Simulator(rule: ruleString("RLR"))
        run.step(200_000)
        let c = try #require(run.blockEntropy())
        #expect(abs(c.patchEntropy - (try #require(naivePatchEntropy(run)))) < 1e-9)
    }

    // MARK: Undo rings nobody can read (F032, F038)

    /// F032: Q16 pins comparison twins without undo rings; the convenience
    /// init now honours it for every rule class.
    @Test func comparisonTwinsRecordNoUndoRing() throws {
        let spiral = try RuleText.detect("Lb1 Fa2 / Rb1 Rb1").rule
        let table = try TwinRun(
            rule: spiral, initialCondition: .blank, flips: [PlacedCell(x: 1, y: 0, symbol: 1)])
        table.step(5_000)
        #expect(table.baseline.stepBackAvailable == 0 && table.perturbed.stepBackAvailable == 0)
        let colony = try TwinRun(
            rule: ruleString("RL"),
            initialCondition: InitialCondition(heads: [
                Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
                Head(id: 1, position: cell(2, 0), direction: .south, state: 1),
            ]),
            flips: [PlacedCell(x: 1, y: 0, symbol: 1)])
        colony.step(5_000)
        #expect(colony.baseline.stepBackAvailable == 0 && colony.perturbed.stepBackAvailable == 0)
        #expect(!colony.baseline.usesAlgebraicReversal)
    }

    /// F038: a surveyed non-reversible rule records nothing — no survey path
    /// ever steps back, and the ring was ~25% of item time and up to 140 MB
    /// per concurrent item.
    @Test func surveyItemsRecordNoUndoRing() throws {
        // The first seeded 2-state table that is not reversible (a
        // reversible single-head run steps back algebraically, ring or not).
        let constraints = RandomRuleConstraints(stateRange: 2...2, symbolRange: 2...3)
        var chosen: SurveyRunner.Item?
        for seed in UInt64(1)...64 where chosen == nil {
            let items = SurveyRunner.items(
                for: SurveyScope(kind: .random(count: 1, constraints: constraints, seed: seed)))
            if let item = items.first, let rule = try? RuleText.detect(item.ruleText).rule,
                !rule.isReversible
            {
                chosen = item
            }
        }
        let item = try #require(chosen)
        let simulator = try #require(
            SurveyRunner.makeSimulator(
                for: item, budget: SurveyBudget(maxSteps: 1_000, wallClockSeconds: 10)))
        simulator.step(1_000)
        #expect(simulator.stepBackAvailable == 0)
        #expect(!simulator.usesAlgebraicReversal)
    }

    // MARK: Halts and the detector layer (F019, F021)

    /// F019: a single-head halt on the fast path retires the dead head's
    /// ring like the general path does — one broken event at the halt step,
    /// an empty readout. Both paths agree event for event.
    @Test func fastPathHaltRetiresTheLiveHighway() throws {
        let rule = try RuleTableCodec.parse("Fb1 H")
        func run(general: Bool) throws -> (events: [SimulationEvent], readout: DetectorReadout) {
            let simulator = try Simulator(rule: rule, topology: .torus(width: 200, height: 200))
            simulator.forceGeneralPath = general
            simulator.attachDetectors(.standard)
            var collected: [SimulationEvent] = []
            while !simulator.isDead {
                simulator.step(64)
                collected.append(contentsOf: simulator.drainEvents())
            }
            return (collected, try #require(simulator.detectorReadout))
        }
        let fast = try run(general: false)
        let general = try run(general: true)
        #expect(fast.events == general.events)
        #expect(
            fast.events.contains { if case .highwayDetected(96, 1, _, _) = $0 { return true } else { return false } })
        #expect(fast.events.contains(.headHalted(id: 0, step: 201, cause: .haltAction)))
        #expect(fast.events.contains(.highwayBroken(step: 201, period: 1, head: nil)))
        #expect(fast.readout.highways.isEmpty)
        #expect(general.readout.highways.isEmpty)
        // The broken event follows the halt, as the log reads it.
        let order = fast.events.compactMap { event -> String? in
            switch event {
            case .headHalted: "halt"
            case .highwayBroken: "broken"
            case .simulationDied: "died"
            default: nil
            }
        }
        #expect(order == ["halt", "broken", "died"] || order == ["halt", "died", "broken"])
    }

    // MARK: Head cap episodes (F001)

    /// F001: one `headCapReached` per cap EPISODE — the first suppressed
    /// spawn announces it, and only a successful spawn or a drop below the
    /// cap re-arms it. Replay-invariant across step-back.
    @Test func headCapAnnouncesOncePerEpisode() throws {
        // Head A spawns every step; head B (state 2) halts at step 4 on the
        // placed b, freeing a slot — A's step-4 spawn succeeds and ends the
        // episode; step 5's suppression opens the next one.
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1] / Fa2 H")
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(10, 0), direction: .south, state: 2),
        ]
        let cells: [CellCoord: UInt8] = [cell(10, -3): 1]
        for sim in TestImplementations.all(rule: rule, heads: heads, cells: cells, headCap: 2) {
            var sim = sim
            sim.step(10)
            #expect(sim.liveHeads.count == 2, "\(type(of: sim).implementationName)")
        }
        let engine = try Simulator(rule: rule, cells: cells, heads: heads, headCap: 2)
        engine.step(10)
        let capSteps = engine.drainEvents().compactMap { event -> UInt64? in
            if case .headCapReached(let step, 2) = event { return step }
            return nil
        }
        #expect(capSteps == [1, 5])
        #expect(engine.headCapEpisodeCount == 2)
        // The reference stepper agrees step for step.
        var reference = ReferenceSimulator(rule: rule, heads: heads, cells: cells, headCap: 2)
        reference.step(10)
        let referenceSteps = reference.events.compactMap { event -> UInt64? in
            if case .headCapReached(let step, 2) = event { return step }
            return nil
        }
        #expect(referenceSteps == [1, 5])
        // Step-back restores the latch, so a replay announces nothing the
        // uninterrupted run did not.
        engine.stepBack(7)
        #expect(engine.stepCount == 3)
        engine.step(7)
        let replayed = engine.drainEvents().compactMap { event -> UInt64? in
            if case .headCapReached(let step, _) = event { return step }
            return nil
        }
        #expect(replayed == [5], "only the second episode's start lies in the replayed window")
    }

    // MARK: Growth series on a torus (F280)

    /// F280: the farthest-head distance is measured in the world's own
    /// metric — on a torus never beyond the half-diagonal.
    @Test func growthDistanceUsesTheTorusMetric() throws {
        let torus = try Simulator(rule: ruleString("RL"), topology: .torus(width: 64, height: 64))
        torus.attachDetectors(.standard)
        torus.step(20_000)
        let series = torus.growthSeries
        #expect(series.count > 50)
        #expect(series.allSatisfy { $0.distanceFromOrigin <= 45.26 }, "\(series.map(\.distanceFromOrigin).max() ?? -1)")
        // A head one cell west of the origin sits at wrapped x = 63: distance 1.
        let edge = try Simulator(
            rule: ruleString("F"),
            heads: [Head(id: 0, position: cell(0, 0), direction: .west, state: 1)],
            topology: .torus(width: 64, height: 64))
        edge.attachDetectors(.standard)
        edge.step(1)
        #expect(edge.heads[0].position.x == 63)
        #expect(abs((edge.growthSeries.last?.distanceFromOrigin ?? -1) - 1) < 1e-12)
        // The plane is untouched: every sample's distance is the head's
        // Euclidean distance at that sample's step (a second run stepped
        // exactly to it — the geometric schedule never lands on the step a
        // run stops at, so a check guarded on that was dead; post-batch
        // review).
        let plane = try Simulator(rule: ruleString("RL"))
        plane.attachDetectors(.standard)
        plane.step(20_000)
        let samples = plane.growthSeries
        #expect(samples.count > 50)
        let replay = try Simulator(rule: ruleString("RL"))
        for sample in samples where sample.step > 0 {
            replay.step(Int(sample.step - replay.stepCount))
            let head = replay.heads[0].position
            let expected = (Double(head.x) * Double(head.x) + Double(head.y) * Double(head.y)).squareRoot()
            #expect(abs(sample.distanceFromOrigin - expected) < 1e-9, "step \(sample.step)")
        }
    }
}
