import Testing
import TurmiteCore

/// SPEC.md §11.2 — convention pins. Frozen forever.
@Suite struct ConventionPinTests {
    @Test func turnNorthRightIsEast() {
        // Turk 2025 §3's own worked example.
        #expect(Direction.north.turned(.right) == .east)
    }

    @Test func turnNorthLeftIsWest() {
        #expect(Direction.north.turned(.left) == .west)
    }

    @Test func directionDeltas() {
        // §2.5: Δ(N)=(0,1), Δ(E)=(1,0), Δ(S)=(0,−1), Δ(W)=(−1,0).
        #expect(Direction.north.delta == (0, 1))
        #expect(Direction.east.delta == (1, 0))
        #expect(Direction.south.delta == (0, -1))
        #expect(Direction.west.delta == (-1, 0))
    }

    @Test func turnEncodings() {
        // §2.5: t(F,R,B,L) = (0,1,2,3).
        #expect(Turn.forward.rawValue == 0)
        #expect(Turn.right.rawValue == 1)
        #expect(Turn.back.rawValue == 2)
        #expect(Turn.left.rawValue == 3)
    }

    @Test func directionEncodings() {
        // §2.5: N=0, E=1, S=2, W=3.
        #expect(Direction.north.rawValue == 0)
        #expect(Direction.east.rawValue == 1)
        #expect(Direction.south.rawValue == 2)
        #expect(Direction.west.rawValue == 3)
    }

    /// §11.2: RL from blank — after step 1, cell (0,0) holds b, head at (1,0)
    /// facing East. Runs against every stepping implementation.
    @Test func langtonFirstStep() {
        for var sim in TestImplementations.all(rule: ruleString("RL")) {
            sim.step(1)
            #expect(sim.symbol(at: cell(0, 0)) == 1, "cell (0,0) holds b")
            let head = try! #require(sim.liveHeads.first)
            #expect(head.position == cell(1, 0))
            #expect(head.direction == .east)
            #expect(head.state == 1)
        }
    }
}

/// Registry of implementations under test: the naïve reference stepper and
/// the optimised engine on both of its code paths (§11.1).
enum TestImplementations {
    static func all(
        rule: MachineRule,
        heads: [Head] = [.initial],
        cells: [CellCoord: UInt8] = [:],
        topology: Topology = .infinite,
        headCap: Int = 1 << 20
    ) -> [any SteppingImplementation] {
        [
            ReferenceSimulator(
                rule: rule, heads: heads, cells: cells, topology: topology, headCap: headCap),
            EngineFastHarness(
                rule: rule, heads: heads, cells: cells, topology: topology, headCap: headCap),
            EngineGeneralHarness(
                rule: rule, heads: heads, cells: cells, topology: topology, headCap: headCap),
        ]
    }
}
