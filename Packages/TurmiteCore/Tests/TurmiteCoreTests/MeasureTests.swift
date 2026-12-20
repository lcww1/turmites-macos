import Foundation
import Testing
@_spi(Testing) import TurmiteCore

/// SPEC.md §11.12 — measures (box dimension, block entropy) and the TwinRun
/// perturbation harness.
@Suite struct MeasureTests {
    // MARK: Box-counting dimension sanity (§11.12)

    /// F005: a track box spanning both Int32 axes saturates instead of
    /// trapping; the checked form reports the overflow.
    @Test func cellRectAreaSaturatesInsteadOfTrapping() {
        let full = CellRect(minX: .min, minY: .min, maxX: .max, maxY: .max)
        #expect(full.width == 1 << 32 && full.height == 1 << 32)
        #expect(full.area == Int.max)
        #expect(full.checkedArea == nil)
        let small = CellRect(minX: -1, minY: -1, maxX: 1, maxY: 1)
        #expect(small.area == 9 && small.checkedArea == 9)
    }

    /// F055: allocated tiles at the Int32 corners no longer overflow the
    /// patch-origin strips.
    @Test func blockEntropySurvivesTilesAtTheGridCorners() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator.step(40)
        try simulator.editCells([
            (cell: CellCoord(x: .max, y: 0), symbol: 1), (cell: CellCoord(x: 0, y: .min), symbol: 1),
        ])
        #expect(simulator.blockEntropy() != nil)
        #expect(simulator.boxCountingDimension() != nil)
    }

    @Test func blockEntropyIsNilForAFullRangeBox() throws {
        let heads = [
            Head(id: 0, position: CellCoord(x: .min, y: .min), direction: .north, state: 1),
            Head(id: 1, position: CellCoord(x: .max, y: .max), direction: .north, state: 1),
        ]
        let simulator = try Simulator(rule: ruleString("RL"), heads: heads)
        #expect(simulator.stats.trackBoundingBox?.area == Int.max)
        #expect(simulator.blockEntropy() == nil)
    }

    @Test func segmentFitsDimensionOne() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator._markTrackForTesting((0..<256).map { cell(Int32($0), 0) })
        let readout = try #require(simulator.boxCountingDimension())
        #expect(abs(readout.dimension - 1) <= 0.15)
        #expect(readout.counts.first == BoxCount(side: 1, count: 256))
    }

    @Test func diagonalSegmentFitsDimensionOne() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator._markTrackForTesting((0..<256).map { cell(Int32($0), Int32($0)) })
        let readout = try #require(simulator.boxCountingDimension())
        #expect(abs(readout.dimension - 1) <= 0.15)
    }

    @Test func filledSquareFitsDimensionTwo() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        var cells: [CellCoord] = []
        for y in 0..<256 {
            for x in 0..<256 {
                cells.append(cell(Int32(x), Int32(y)))
            }
        }
        simulator._markTrackForTesting(cells)
        let readout = try #require(simulator.boxCountingDimension())
        #expect(abs(readout.dimension - 2) <= 0.15)
        #expect(readout.counts.last == BoxCount(side: 64, count: 16))
    }

    @Test func boxDimensionWorksOnTorus() throws {
        let simulator = try Simulator(
            rule: ruleString("RL"), topology: .torus(width: 100, height: 60))
        simulator._markTrackForTesting((0..<100).map { cell(Int32($0), 7) })
        let readout = try #require(simulator.boxCountingDimension())
        #expect(abs(readout.dimension - 1) <= 0.2)
    }

    // MARK: Block entropy

    @Test func entropyOfCheckerboardRegion() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        var track: [CellCoord] = []
        var edits: [(cell: CellCoord, symbol: UInt8)] = []
        for y in 0..<64 {
            for x in 0..<64 {
                let c = cell(Int32(x), Int32(y))
                track.append(c)
                if (x + y) % 2 == 0 {
                    edits.append((cell: c, symbol: 1))
                }
            }
        }
        simulator._markTrackForTesting(track)
        try simulator.editCells(edits)
        let readout = try #require(simulator.blockEntropy())
        #expect(readout.regionArea == 64 * 64)
        // Half blank, half symbol 1: S₁ = 1 bit exactly.
        #expect(abs(readout.cellEntropy - 1) < 1e-9)
        // Two alternating 2×2 patch types: 1 bit per patch, 0.25 bits per
        // cell (up to the 1985/1984 split of the odd 63×63 origin count).
        #expect(abs(readout.patchEntropy - 0.25) < 1e-6)
    }

    @Test func entropyOfBlankRegionIsZero() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator._markTrackForTesting(
            (0..<32).flatMap { y in (0..<32).map { x in cell(Int32(x), Int32(y)) } })
        let readout = try #require(simulator.blockEntropy())
        #expect(readout.cellEntropy == 0)
        #expect(readout.patchEntropy == 0)
    }

    /// The bbox is the region: symbols outside it must not contribute.
    @Test func entropyClipsToTrackBoundingBox() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator._markTrackForTesting([cell(0, 0), cell(3, 3)])
        try simulator.editCells([
            (cell: cell(1, 1), symbol: 1),
            (cell: cell(200, 200), symbol: 1),  // outside the bbox
        ])
        let readout = try #require(simulator.blockEntropy())
        #expect(readout.regionArea == 16)
        let p = 1.0 / 16.0
        let q = 15.0 / 16.0
        let expected = -(p * log2(p) + q * log2(q))
        #expect(abs(readout.cellEntropy - expected) < 1e-9)
    }

    // MARK: TwinRun (§11.12)

    // MARK: Window census (§9's 21×21 anomaly probe)

    @Test func windowCensusCountsEverySymbolIncludingBlank() throws {
        let simulator = try Simulator(rule: ruleString("RLR"))
        // A 3×3 block of twos at the origin, a single one just outside
        // radius 1, everything else blank.
        var edits: [(cell: CellCoord, symbol: UInt8)] = []
        for y in Int32(-1)...1 { for x in Int32(-1)...1 { edits.append((cell(x, y), 2)) } }
        edits.append((cell(2, 0), 1))
        try simulator.editCells(edits)
        let r1 = simulator.windowCensus(centre: cell(0, 0), radius: 1)
        #expect(r1.side == 3 && r1.cellCount == 9)
        #expect(r1.counts == [0, 0, 9])
        let r2 = simulator.windowCensus(centre: cell(0, 0), radius: 2)
        #expect(r2.counts == [25 - 9 - 1, 1, 9])
        #expect(r2.counts.reduce(0, +) == r2.cellCount)
        #expect(abs(r2.shares[2] - 9.0 / 25.0) < 1e-12)
        // Radius 0 is the single cell; negative radii clamp to it.
        #expect(simulator.windowCensus(centre: cell(2, 0), radius: 0).counts == [0, 1, 0])
        #expect(simulator.windowCensus(centre: cell(2, 0), radius: -5).radius == 0)
        // Off-centre windows and the clamp at the maximum radius.
        #expect(simulator.windowCensus(centre: cell(2, 0), radius: 1).counts == [5, 1, 3])
        let big = simulator.windowCensus(centre: cell(0, 0), radius: 10_000)
        #expect(big.radius == Simulator.windowCensusMaxRadius)
        #expect(big.counts == [big.cellCount - 10, 1, 9])
    }

    /// A centre within the radius of the Int32 limits (reachable from the
    /// Custom fields) must terminate and count every position — the first
    /// cut's wrapping `x <= maxX` loop never exited at maxX == Int32.max.
    @Test func windowCensusSurvivesTheInt32Edge() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        try simulator.editCells([(cell: cell(Int32.max, Int32.min), symbol: 1)])
        for centre in [
            cell(Int32.max - 10, 0), cell(Int32.max, Int32.min), cell(Int32.min + 3, Int32.max - 3),
        ] {
            let census = simulator.windowCensus(centre: centre, radius: 10)
            #expect(census.counts.reduce(0, +) == 441, "\(centre)")
        }
        #expect(simulator.windowCensus(centre: cell(Int32.max, Int32.min), radius: 10).counts == [440, 1])
    }

    @Test func windowCensusWrapsOnTorus() throws {
        let simulator = try Simulator(
            rule: ruleString("RL"), topology: .torus(width: 8, height: 8))
        try simulator.editCells([(cell: cell(7, 7), symbol: 1)])
        // Radius 1 around the origin reaches (−1, −1), which is (7, 7).
        #expect(simulator.windowCensus(centre: cell(0, 0), radius: 1).counts == [8, 1])
        // A window larger than the torus counts positions, not distinct
        // cells: 9 × 9 positions wrap onto 64 cells — x = ±4 both land on
        // column 4, so cell (4, 4) is counted four times.
        try simulator.editCells([(cell: cell(4, 4), symbol: 1)])
        let oversized = simulator.windowCensus(centre: cell(0, 0), radius: 4)
        #expect(oversized.cellCount == 81)
        #expect(oversized.counts == [81 - 1 - 4, 1 + 4])
    }

    /// Propp's probe itself (Gale 1998 p. 94): his central 21×21 of ant 5
    /// at "150 million" steps held 79 blanks, 190 ones, 172 twos. Chaos
    /// churns the window, so an approximate step cannot reproduce his
    /// counts; what this engine holds at EXACTLY 150,000,000 is pinned here
    /// as a golden (the Ant 5 preset's blurb quotes it). Release only: 150M
    /// steps is ~5 s at release speed and minutes in debug.
    @Test(.enabled(if: !TestSupport.isDebug)) func proppAnomalyProbeGolden() throws {
        let simulator = try Simulator(rule: ruleString("RLR"))
        let target: UInt64 = 150_000_000
        while simulator.stepCount < target {
            simulator.step(Int(min(1 << 24, target - simulator.stepCount)))
        }
        let census = simulator.windowCensus(centre: cell(0, 0), radius: 10)
        #expect(census.side == 21)
        #expect(census.counts == [128, 149, 164])
    }

    @Test func zeroPerturbationMeansZeroHamming() throws {
        #if DEBUG
            let steps = 100_000
        #else
            let steps = 1_000_000
        #endif
        let twin = try TwinRun(
            rule: ruleString("RL"), initialCondition: .blank, flips: [])
        twin.step(steps)
        twin.recordSample()
        #expect(twin.hammingSeries.allSatisfy { $0.distance == 0 })
        #expect(twin.hammingDistance() == 0)
        #expect(twin.differenceTiles().isEmpty)
        #expect(twin.stepCount == UInt64(steps))
    }

    @Test func flippedCellDivergesAndBothBuildHighways() throws {
        let twin = try TwinRun(
            rule: ruleString("RL"), initialCondition: .blank,
            flips: [PlacedCell(x: 1, y: 0, symbol: 1)],
            detectors: .standard)
        // H(0) counts the flip itself.
        #expect(twin.hammingSeries.first?.distance == 1)

        // Learn 3 counts differing symbols. The distance can shrink again.
        twin.step(14)
        #expect(twin.hammingDistance() == 15)
        twin.step(3)
        #expect(twin.hammingDistance() == 9)
        twin.step(10_000 - 17)
        twin.recordSample()
        #expect(twin.hammingSeries.last?.step == 10_000)
        #expect(twin.hammingSeries.last?.distance == 1_551)

        twin.step(90_000)
        let baseEvents = twin.baseline.drainEvents()
        let twinEvents = twin.drainPerturbedEvents()
        func hasHighway(_ events: [SimulationEvent]) -> Bool {
            events.contains {
                if case .highwayDetected = $0 { return true }
                return false
            }
        }
        #expect(hasHighway(baseEvents), "the unperturbed twin builds a highway by 10⁵")
        #expect(hasHighway(twinEvents), "the perturbed twin still builds a highway by 10⁵")
    }

    @Test func differenceTilesMatchHammingDistance() throws {
        let twin = try TwinRun(
            rule: ruleString("RL"), initialCondition: .blank,
            flips: [PlacedCell(x: 1, y: 0, symbol: 1)])
        twin.step(20_000)
        let distance = twin.hammingDistance()
        #expect(distance > 0)
        let bits = twin.differenceTiles().reduce(0) { sum, tile in
            sum + tile.mask.reduce(0) { $0 + $1.nonzeroBitCount }
        }
        #expect(bits == distance)
    }

    /// F057: when the perturbed twin dies mid-chunk the baseline has run
    /// past it; the comparison freezes at the last lockstep sample instead
    /// of sampling two worlds at different steps, and says where it ended.
    @Test func twinDeathFreezesTheComparisonInLockstep() throws {
        // "Fa1 H": straight north on blanks, halt on a 1. Only the perturbed
        // copy has a 1 ahead of the head, at (0, 50): it halts at step 51.
        let rule = try RuleTableCodec.parse("Fa1 H")
        let twin = try TwinRun(
            rule: rule, initialCondition: .blank, flips: [PlacedCell(x: 0, y: 50, symbol: 1)])
        let executed = twin.step(10_000)
        #expect(twin.perturbed.isDead && twin.perturbed.stepCount == 51)
        #expect(executed == 51 || executed == 50, "\(executed)")
        #expect(twin.endedAtStep == 51)
        #expect(twin.baseline.stepCount >= 51)
        let lockstep = twin.inLockstep
        let lastBefore = twin.hammingSeries.last!
        twin.recordSample()
        #expect(twin.hammingSeries.last! == lastBefore || lockstep, "no sample across unequal steps")
        #expect(twin.hammingSeries.allSatisfy { $0.step <= 51 })
        // The frozen readout stays self-consistent.
        let bits = twin.differenceTiles().reduce(0) { sum, tile in
            sum + tile.mask.reduce(0) { $0 + $1.nonzeroBitCount }
        }
        #expect(bits == twin.hammingDistance())
        #expect(twin.isDead)
    }

    /// F078: the per-region difference cache must track every change —
    /// after more stepping the distance equals a naive count over both
    /// twins' cells, sample after sample.
    @Test func hammingCacheTracksEveryChange() throws {
        let twin = try TwinRun(
            rule: ruleString("RRLL"), initialCondition: .blank,
            flips: [PlacedCell(x: 1, y: 0, symbol: 1)])
        func naive() -> Int {
            var cells: [CellCoord: (UInt8, UInt8)] = [:]
            for (cell, symbol) in twin.baseline.nonBlankCellsSorted() { cells[cell, default: (0, 0)].0 = symbol }
            for (cell, symbol) in twin.perturbed.nonBlankCellsSorted() { cells[cell, default: (0, 0)].1 = symbol }
            return cells.values.filter { $0.0 != $0.1 }.count
        }
        for _ in 0..<6 {
            twin.step(7_000)
            twin.recordSample()
            #expect(twin.hammingDistance() == naive())
            #expect(twin.hammingSeries.last?.distance == naive())
            let bits = twin.differenceTiles().reduce(0) { sum, tile in
                sum + tile.mask.reduce(0) { $0 + $1.nonzeroBitCount }
            }
            #expect(bits == naive())
        }
    }

    /// F066: the Lab's paused refresh passes a tile valve; nil says "too
    /// large for an on-demand measure" instead of pinning the actor.
    @Test func blockEntropyValveRefusesLargeWorlds() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator.step(20_000)
        #expect(simulator.gridFootprint.tileCount > 1)
        #expect(simulator.blockEntropy(maxTiles: 1) == nil)
        #expect(simulator.blockEntropy() != nil)
        #expect(simulator.blockEntropy(maxTiles: simulator.gridFootprint.tileCount) != nil)
        // A torus is one region whatever its size, so its valves are in
        // cells: the track box for the entropy, the grid for the box
        // dimension (post-batch review: the tile valve never engaged there).
        let torus = try Simulator(rule: ruleString("RL"), topology: .torus(width: 2_048, height: 2_048))
        torus.step(2_000)
        let box = try #require(torus.stats.trackBoundingBox)
        #expect(box.minX == 0 && box.maxX == 2_047, "the default start wraps: the box is the grid")
        #expect(torus.blockEntropy(maxTiles: 1, maxCells: 1 << 20) == nil)
        #expect(torus.blockEntropy(maxTiles: 1, maxCells: 1 << 22) != nil)
        #expect(torus.boxCountingDimension(maxCells: 1 << 20) == nil)
        #expect(torus.boxCountingDimension(maxCells: 1 << 22) != nil)
        // The torus 1×1 pass walks the box, so a sparse world on a big
        // torus still agrees with the plane's definition.
        let small = try Simulator(rule: ruleString("RL"), topology: .torus(width: 4_096, height: 4_096),
            )
        small.step(50)
        #expect(small.blockEntropy() != nil)
    }

    @Test func lockstepOnTorus() throws {
        let twin = try TwinRun(
            rule: ruleString("RL"),
            initialCondition: .blank,
            flips: [PlacedCell(x: 3, y: 3, symbol: 1)],
            topology: .torus(width: 64, height: 64))
        twin.step(50_000)
        twin.recordSample()
        #expect(twin.stepCount == 50_000)
        #expect(twin.hammingSeries.last!.step == 50_000)
        let bits = twin.differenceTiles().reduce(0) { sum, tile in
            sum + tile.mask.reduce(0) { $0 + $1.nonzeroBitCount }
        }
        #expect(bits == twin.hammingDistance())
    }

    // MARK: Truchet support (§5.2)

    @Test func truchetGatingAndOrientation() {
        let langton = ruleString("RL")
        let head = Head.initial
        let support = TruchetSupport(rule: langton, initialHead: head)
        #expect(support != nil)
        // RF contains F; (B)RL's prefix contains B; the spiral is a turmite:
        // all outside §5.2's gate.
        #expect(TruchetSupport(rule: ruleString("RF"), initialHead: head) == nil)
        #expect(
            TruchetSupport(rule: ruleString("BRL", transient: 1), initialHead: head) == nil)
        let spiral = try! RuleText.detect("Lb1 Fa2 / Rb1 Rb1").rule
        #expect(TruchetSupport(rule: spiral, initialHead: head) == nil)

        // Default start (N heading at (0,0)): home is a v-cell; RL's blank
        // symbol turns R, so home draws orientation B and its (x+y)-odd
        // neighbours draw A — the classic alternating Truchet circles.
        if let support {
            #expect(support.orientationA(symbol: 0, x: 0, y: 0) == false)
            #expect(support.orientationA(symbol: 0, x: 1, y: 0) == true)
            #expect(support.orientationA(symbol: 1, x: 0, y: 0) == true)
        }
    }

    /// F282: GPST §3's h/v chessboard needs both seams to preserve (x + y)
    /// parity, so the Truchet view exists on the plane and on even-sided
    /// tori only; the home cell's class comes from its wrapped position.
    @Test func truchetSupportNeedsAnEvenSidedWorld() {
        let rl = ruleString("RL")
        let home = Head.initial
        #expect(TruchetSupport(rule: rl, initialHead: home, topology: .infinite) != nil)
        #expect(TruchetSupport(rule: rl, initialHead: home, topology: .torus(width: 64, height: 64)) != nil)
        #expect(TruchetSupport(rule: rl, initialHead: home, topology: .torus(width: 2, height: 200)) != nil)
        #expect(TruchetSupport(rule: rl, initialHead: home, topology: .torus(width: 65, height: 65)) == nil)
        #expect(TruchetSupport(rule: rl, initialHead: home, topology: .torus(width: 51, height: 40)) == nil)
        #expect(TruchetSupport(rule: rl, initialHead: home, topology: .torus(width: 64, height: 1)) == nil)
        // A head typed outside [0, w) classifies like its wrapped twin.
        let outside = Head(id: 0, position: cell(-1, 0), direction: .north, state: 1)
        let wrapped = Head(id: 0, position: cell(63, 0), direction: .north, state: 1)
        let torus = Topology.torus(width: 64, height: 64)
        #expect(
            TruchetSupport(rule: rl, initialHead: outside, topology: torus)?.parityPhase
                == TruchetSupport(rule: rl, initialHead: wrapped, topology: torus)?.parityPhase)
        // An odd torus has no contour either.
        let odd = try! Simulator(rule: rl, topology: .torus(width: 65, height: 65))
        #expect(odd.truchetContour() == nil)
    }

    /// F283: on a torus the contour walks wrapped cells, so each seam
    /// crossing starts a new strand instead of a world-spanning stroke; the
    /// walk still closes in state space (the arc-following map is a
    /// bijection on a finite world).
    @Test func torusContourBreaksAtTheSeamAndStaysInTheGrid() throws {
        let simulator = try Simulator(rule: ruleString("RL"), topology: .torus(width: 64, height: 64))
        simulator.step(2_000)
        let contour = try #require(simulator.truchetContour())
        #expect(!contour.truncated && contour.isClosed)
        #expect(!contour.seamBreaks.isEmpty, "RL's contour on a 64×64 torus crosses the seam")
        #expect(contour.points.allSatisfy { $0.x >= 0 && $0.x <= 64 && $0.y >= 0 && $0.y <= 64 })
        var strandStart = 0
        for breakIndex in contour.seamBreaks + [contour.points.count] {
            #expect(breakIndex > strandStart, "every strand has points")
            for i in (strandStart + 1)..<breakIndex {
                let gap = contour.points[i] - contour.points[i - 1]
                #expect(abs(gap.x) < 1 && abs(gap.y) < 1, "a strand is continuous: gap \(gap) at \(i)")
            }
            strandStart = breakIndex
        }
        // The plane never breaks.
        let plane = try Simulator(rule: ruleString("RL"))
        plane.step(2_000)
        #expect(try #require(plane.truchetContour()).seamBreaks.isEmpty)
    }

    @Test func blankWorldContourIsAFourArcCircle() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        let contour = try #require(simulator.truchetContour())
        #expect(contour.arcCount == 4)
        #expect(!contour.truncated && contour.isClosed && contour.seamBreaks.isEmpty)
        let first = try #require(contour.points.first)
        let last = try #require(contour.points.last)
        #expect(abs(first.x - last.x) < 1e-9 && abs(first.y - last.y) < 1e-9)
    }

    @Test func antTwelveContourClosesAtTheBeaver() throws {
        let simulator = try Simulator(rule: ruleString("RRLL"))
        simulator.step(16_464)
        let contour = try #require(simulator.truchetContour())
        #expect(!contour.truncated, "GPST: contours are finite closed curves")
        #expect(contour.arcCount > 4)
        let first = try #require(contour.points.first)
        let last = try #require(contour.points.last)
        #expect(abs(first.x - last.x) < 1e-9 && abs(first.y - last.y) < 1e-9)
    }
}
