import Foundation
import Testing
@_spi(Testing) import TurmiteCore

/// The edge of the representable grid (QUESTIONS.md Q25): §2.5's ℤ² is
/// stored as Int32 (§4.1), and a head whose move would leave that range
/// halts in place — before writing, exactly as an `H` entry would — with
/// `HaltCause.coordinateLimit`. The plane never silently wraps into a
/// 2³²-torus (review F308/F309).
@Suite struct BoundaryTests {
    private static func head(_ x: Int32, _ y: Int32, _ direction: Direction, id: UInt32 = 0) -> Head {
        Head(id: id, position: CellCoord(x: x, y: y), direction: direction, state: 1)
    }

    /// (x, y, heading) triples whose very first forward move leaves the grid.
    static let edges: [(Int32, Int32, Direction)] = [
        (Int32.max, 0, .east), (Int32.min, 0, .west),
        (0, Int32.max, .north), (0, Int32.min, .south),
        (Int32.max, Int32.max, .north),
    ]

    @Test(arguments: edges)
    func aMoveOffTheGridHaltsBeforeWriting(start: (Int32, Int32, Direction)) throws {
        let rule = try RuleTableCodec.parse("Fb1 Fb1")
        let simulator = try Simulator(rule: rule, heads: [Self.head(start.0, start.1, start.2)])
        simulator.step(10)
        #expect(simulator.stepCount == 1, "the halting step is consumed")
        #expect(simulator.isDead)
        #expect(simulator.symbol(at: CellCoord(x: start.0, y: start.1)) == 0, "no write")
        #expect(simulator.stats.trackBoundingBox == CellRect(cell: CellCoord(x: start.0, y: start.1)))
        #expect(
            simulator.drainEvents() == [
                .headHalted(id: 0, step: 1, cause: .coordinateLimit), .simulationDied(step: 1),
            ])
    }

    @Test func theHaltLandsOnTheBoundaryStep() throws {
        let rule = try RuleTableCodec.parse("Fb1 Fb1")
        let simulator = try Simulator(rule: rule, heads: [Self.head(Int32.max - 3, 0, .east)])
        simulator.step(100)
        #expect(simulator.stepCount == 4)
        #expect(simulator.stats.distinctCellsVisited == 4)
        #expect(
            simulator.stats.trackBoundingBox
                == CellRect(minX: Int32.max - 3, minY: 0, maxX: Int32.max, maxY: 0),
            "the box never wraps")
        #expect(simulator.symbol(at: CellCoord(x: Int32.max - 1, y: 0)) == 1, "the moves wrote")
        #expect(simulator.symbol(at: CellCoord(x: Int32.max, y: 0)) == 0, "the halting step did not")
        #expect(simulator.drainEvents().first == .headHalted(id: 0, step: 4, cause: .coordinateLimit))
    }

    @Test func otherHeadsContinueAfterABoundaryHalt() throws {
        let rule = try RuleTableCodec.parse("Fb1 Fb1")
        let simulator = try Simulator(
            rule: rule, heads: [Self.head(Int32.max, 0, .east), Self.head(0, 0, .north, id: 1)])
        simulator.step(10)
        #expect(simulator.stepCount == 10)
        #expect(simulator.heads.map(\.id) == [1])
        #expect(simulator.heads.first?.position == CellCoord(x: 0, y: 10))
        #expect(simulator.stats.haltedHeadCount == 1)
        #expect(simulator.symbol(at: CellCoord(x: .max, y: 0)) == 0)
        #expect(simulator.drainEvents() == [.headHalted(id: 0, step: 1, cause: .coordinateLimit)])
        #expect(simulator.boundaryHaltCount == 1)
    }

    /// The torus has no edge: its coordinates stay far inside ±2³¹.
    @Test func theTorusStillWraps() throws {
        let rule = try RuleTableCodec.parse("Fb1 Fb1")
        let simulator = try Simulator(
            rule: rule, heads: [Self.head(19, 0, .east)], topology: .torus(width: 20, height: 12))
        simulator.step(3)
        #expect(simulator.heads.first?.position == CellCoord(x: 2, y: 0))
        #expect(!simulator.isDead)
    }

    /// §11.1 at the corner: the fast path, the general path and the
    /// reference stepper agree step for step, events included.
    @Test(arguments: ["F", "RL", "LRR", "RRLL"])
    func enginePathsAndTheReferenceAgreeAtTheEdge(letters: String) throws {
        let rule = ruleString(letters)
        let start = Self.head(Int32.max - 1, Int32.max - 1, .north)
        let fast = try Simulator(rule: rule, heads: [start])
        let general = try Simulator(rule: rule, heads: [start])
        general.forceGeneralPath = true
        var reference = ReferenceSimulator(rule: rule, heads: [start])
        fast.step(300)
        general.step(300)
        reference.step(300)
        #expect(fast.digest() == general.digest(), "\(letters)")
        #expect(fast.stepCount == reference.stepCount, "\(letters)")
        #expect(fast.heads == reference.heads, "\(letters)")
        #expect(fast.stats.haltedHeadCount == reference.haltedHeadCount, "\(letters)")
        let fastEvents = fast.drainEvents()
        #expect(fastEvents == reference.events, "\(letters)")
        #expect(general.drainEvents() == reference.events, "\(letters)")
        if letters == "F" { #expect(fast.isDead, "a straight walker leaves on step 1") }
    }

    @Test func theUndoRingRestoresABoundaryHalt() throws {
        // A non-reversible table (both entries write b): recorded in the ring.
        let rule = try RuleTableCodec.parse("Rb1 Rb1")
        let start = Self.head(Int32.max, 0, .north)
        let simulator = try Simulator(rule: rule, heads: [start])
        simulator.step(1)
        #expect(simulator.isDead)
        #expect(simulator.stepBack(1) == (1, nil))
        #expect(simulator.stepCount == 0)
        #expect(simulator.heads == [start])
        _ = simulator.drainEvents()
        simulator.step(1)
        #expect(
            simulator.drainEvents() == [
                .headHalted(id: 0, step: 1, cause: .coordinateLimit), .simulationDied(step: 1),
            ], "replaying after the undo halts again")
    }

    /// An algebraic run cannot invert a halt: reversal is given up politely
    /// (§4.4's refusal), never computed wrongly.
    @Test func anAlgebraicRunRefusesToRewindPastABoundaryHalt() throws {
        let simulator = try Simulator(rule: ruleString("RL"), heads: [Self.head(Int32.max, 0, .north)])
        #expect(simulator.usesAlgebraicReversal)
        simulator.step(1)
        #expect(simulator.isDead)
        #expect(simulator.stepBackAvailable == 0)
        #expect(simulator.stepBack(1) == (0, .historyExhausted))
        #expect(!simulator.usesAlgebraicReversal)
    }

    /// Post-batch review: the mirror's eviction/re-materialisation helpers,
    /// its inked extent, and the engine's region copy all walk tiles at the
    /// grid's corners without overflowing.
    @Test func mirrorHelpersSurviveTheGridCorners() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator.step(40)
        let corners = [
            CellCoord(x: .max, y: .max), CellCoord(x: .min, y: .min),
            CellCoord(x: .max, y: .min), CellCoord(x: .min, y: .max),
        ]
        try simulator.editCells(corners.map { (cell: $0, symbol: UInt8(1)) })
        var mirror = WorldMirror()
        mirror.apply(simulator.snapshot(dirtySince: 0))
        #expect(corners.allSatisfy { mirror.symbol(at: $0) == 1 })
        #expect(
            mirror.inkedBounds == CellRect(minX: .min, minY: .min, maxX: .max, maxY: .max),
            "the inked extent spans the whole grid")
        let cornerRect = CellRect(minX: .max - 100, minY: .max - 100, maxX: .max, maxY: .max)
        let region = simulator.snapshotRegion(cornerRect)
        #expect(region.map(\.origin) == [CellCoord(x: .max - 63, y: .max - 63)])

        mirror.evictPayloads(keepingNearest: CellCoord(x: 0, y: 0), maximumTiles: 2)
        #expect(mirror.tiles.count == 2 && mirror.evictedOrigins.count >= 4)
        let everything = CellRect(minX: .min, minY: .min, maxX: .max, maxY: .max)
        #expect(mirror.hasEvictedTiles(in: everything))
        #expect(mirror.hasEvictedTiles(in: cornerRect))
        mirror.reinsert(simulator.snapshotRegion(everything))
        #expect(mirror.evictedOrigins.isEmpty)
        #expect(corners.allSatisfy { mirror.symbol(at: $0) == 1 })
        #expect(mirror.inkedBounds == everything)

        #expect(CellCoord.clampedAxis(Double(Int32.max) + 0.5 + 40) == .max)
        #expect(CellCoord.clampedAxis(Double(Int32.min) - 2_400) == .min)
        #expect(CellCoord.clampedAxis(-1e300) == .min && CellCoord.clampedAxis(1e300) == .max)
        #expect(CellCoord.clampedAxis(12.0) == 12)
    }

    @Test func movedCheckedIsNilOffTheGrid() {
        #expect(CellCoord(x: .max, y: 0).movedChecked(.east) == nil)
        #expect(CellCoord(x: .min, y: 0).movedChecked(.west) == nil)
        #expect(CellCoord(x: 0, y: .max).movedChecked(.north) == nil)
        #expect(CellCoord(x: 0, y: .min).movedChecked(.south) == nil)
        #expect(CellCoord(x: .max, y: 0).movedChecked(.west) == CellCoord(x: .max - 1, y: 0))
        #expect(CellCoord(x: 3, y: 4).movedChecked(.north) == CellCoord(x: 3, y: 5))
    }
}
