import Foundation
import Testing
import TurmiteCore

/// SPEC.md §11.8–11.10 and the M6 Turk showcase: every preset transcribed
/// from Turk 2025 (and cross-checked against the code in his repository)
/// is frozen here by a functional test on the shipped Presets.json entry.
/// Numbers are engine-measured and, where Turk's code could be ported,
/// agree with it step for step (QUESTIONS.md Q21, Q22).
@Suite struct TurkShowcaseTests {
    static func preset(_ id: String) throws -> PresetValidationTests.PresetData {
        try #require(
            PresetValidationTests.loadPresets().first { $0.id == id }, "preset \(id) shipped")
    }

    static func simulator(_ id: String) throws -> (Simulator, PresetValidationTests.PresetData) {
        let preset = try Self.preset(id)
        let rule = try RuleText.detect(preset.rule).rule
        let simulator = try Simulator(
            rule: rule, initialCondition: preset.initial ?? .blank,
            topology: preset.topology ?? .infinite)
        return (simulator, preset)
    }

    static func run(_ simulator: Simulator, to step: UInt64) {
        while simulator.stepCount < step, !simulator.isDead {
            simulator.step(Int(min(1 << 20, step - simulator.stepCount)))
        }
    }

    // Head poses are read through `heads.first?` so an early death records
    // a failed expectation instead of trapping the runner.

    // MARK: §11.8 — prime sieve (pins the agreement rule's reading, Q21)

    @Test func primeSieveMarksExactlyThePrimes() throws {
        let (sim, preset) = try Self.simulator("turk-sieve")
        let primes: Set<Int32> = [2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53, 59, 61]
        func markedRows(through top: Int32) -> Set<Int32> {
            Set((2...top).filter { sim.symbol(at: cell(0, $0)) == 1 })
        }
        // 61 is marked at exactly 2,049: still e one step earlier.
        Self.run(sim, to: 2_048)
        #expect(sim.symbol(at: cell(0, 61)) == 4)
        sim.step(1)
        #expect(sim.symbol(at: cell(0, 61)) == 1)
        #expect(markedRows(through: 61) == primes)
        // The preset's "primes to 61" chip sits on a decided column.
        #expect(preset.landmarks.contains { $0.name == "primes to 61" && $0.step == 2_050 })
        Self.run(sim, to: 2_050)
        #expect(markedRows(through: 61) == primes)
        // Stable: nothing in rows ≤ 61 changes afterwards (67 marks at 2,423).
        let snapshot = (0...61).map { sim.symbol(at: cell(0, $0)) }
        Self.run(sim, to: 2_422)
        #expect((0...61).map { sim.symbol(at: cell(0, $0)) } == snapshot)
        // Head census parity with Turk's sequential code (the Python port).
        Self.run(sim, to: 3_000)
        #expect(sim.stats.liveHeadCount == 4_081)
        #expect(sim.stats.spawnedHeadCount == 4_498)
    }

    // MARK: §11.9 — the self-replicator (source correction, Q22)

    /// The template region of the initial pattern (M2: x 26…59, y −69…−1)
    /// as a 34×69 symbol array, row by row from y = −69.
    static func region(_ read: (CellCoord) -> UInt8, originX: Int32, originY: Int32) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(34 * 69)
        for dy in Int32(0)..<69 {
            for dx in Int32(0)..<34 {
                out.append(read(CellCoord(x: originX + dx, y: originY + dy)))
            }
        }
        return out
    }

    @Test func replicatorCopiesItselfAndHandsOver() throws {
        let (sim, preset) = try Self.simulator("turk-replicator")
        let resolved = try #require(preset.initial).resolve(symbolCount: sim.rule.symbolCount)
        let template = Self.region({ resolved.cells[$0] ?? 0 }, originX: 26, originY: -69)
        #expect(template.filter { $0 != 0 }.count == 486)
        // M1 (the passive template below) equals M2 at step 0.
        #expect(Self.region({ resolved.cells[$0] ?? 0 }, originX: 0, originY: -138) == template)

        // Control passes to the copy: the head leaves M2 for M3 at 7,537,597.
        Self.run(sim, to: 7_537_596)
        #expect(sim.heads.first?.position == cell(58, -1))
        sim.step(1)
        #expect(sim.stepCount == 7_537_597)
        #expect(sim.heads.first?.position == cell(58, 0))
        #expect(sim.heads.first?.direction == .north)
        #expect(sim.heads.first?.state == 3)
        // All three machines are identical, cell for cell.
        let read: (CellCoord) -> UInt8 = { sim.symbol(at: $0) }
        #expect(Self.region(read, originX: 52, originY: 0) == template, "the copy M3")
        #expect(Self.region(read, originX: 26, originY: -69) == template, "M2 restored")
        #expect(Self.region(read, originX: 0, originY: -138) == template, "M1 untouched")
        #expect(sim.stats.nonBlankCellCount == 3 * 486)
        // The exact period: four steps later the start pose recurs, shifted
        // by the replicator's (26, 69).
        sim.step(4)
        #expect(sim.stepCount == 7_537_601)
        #expect(sim.heads.first?.position == cell(29 + 26, -68 + 69))
        #expect(sim.heads.first?.direction == .west)
        #expect(sim.heads.first?.state == 3)
        #expect(preset.landmarks.contains { $0.name == "control passes to the copy" && $0.step == 7_537_597 })

        // Turk's published 7,544,430 lies inside the copy's own run: M3 is
        // already executing (differs from the template) — Q22.
        Self.run(sim, to: 7_544_430)
        #expect(Self.region(read, originX: 52, originY: 0) != template)

        if !TestSupport.isDebug {
            // Second generation: the copy copies, one period later.
            Self.run(sim, to: 7_537_597 + 7_537_601 - 1)
            sim.step(1)
            #expect(sim.heads.first?.position == cell(58 + 26, 0 + 69))
            #expect(sim.heads.first?.direction == .north && sim.heads.first?.state == 3)
            #expect(Self.region(read, originX: 78, originY: 69) == template, "M4")
            #expect(sim.stats.nonBlankCellCount == 4 * 486)
        }
    }

    // MARK: §11.10 — dragon curve vs the regular paper-folding sequence

    /// OEIS A014577 with 1 = R: term n is R iff (n / 2^v₂(n)) ≡ 1 (mod 4).
    static func paperFolding(folds k: Int) -> [Character] {
        (1..<(1 << k)).map { n in ((n >> n.trailingZeroBitCount) & 3) == 1 ? "R" : "L" }
    }

    /// Fold k is complete (no marked cells, 2^(k+1) path cells) first at
    /// this step — engine-measured for k = 1…13 and fitted exactly.
    static func foldCompleteStep(_ k: Int) -> UInt64 {
        let square: Int = 1 << (2 * k + 3)
        let linear: Int = 3 * (1 << (k + 1))
        return UInt64((square + linear - 20) / 3)
    }

    @Test func dragonCurveTurnsAreThePaperFoldingSequence() throws {
        #expect(String(Self.paperFolding(folds: 4)) == "RRLRRLLRRRLLRLL")
        // The recurrence S(k+1) = S(k), R, reverse(flip(S(k))) agrees.
        var s: [Character] = []
        for k in 1...8 {
            s = s + ["R"] + s.reversed().map { $0 == "R" ? "L" : "R" }
            #expect(s == Self.paperFolding(folds: k))
        }
        let (sim, preset) = try Self.simulator("turk-dragon")
        for k in [4, 8] {
            let expectedStep = Self.foldCompleteStep(k)
            let chip = preset.landmarks.first { $0.name == "fold \(k)" }
            #expect(chip?.step == expectedStep, "fold \(k) chip")
        }
        for k in 4...8 {
            Self.run(sim, to: Self.foldCompleteStep(k))
            let half = 1 << (k - 1)
            // b right turns, c left turns, d straights; no marked e/f/g.
            #expect(sim.stats.nonBlankCellCounts == [0, half, half - 1, 2 * half + 1, 0, 0, 0], "fold \(k)")
            #expect(sim.heads.first?.state == 4)
            // Walk from the fixed end (the origin) entering heading east.
            var position = CellCoord(x: 0, y: 0)
            var heading = Direction.east
            var turns: [Character] = []
            var cells = 0
            let bound = (1 << (k + 1)) + 1
            while cells < bound {
                let symbol = sim.symbol(at: position)
                if symbol == 0 { break }
                cells += 1
                switch symbol {
                case 1: heading = heading.turned(.right); turns.append("R")
                case 2: heading = heading.turned(.left); turns.append("L")
                case 3: break
                default: Issue.record("marked symbol \(symbol) at \(position) on a completed fold-\(k) path")
                }
                position = position.moved(heading)
            }
            #expect(cells == 1 << (k + 1), "fold \(k) path length (a cycle would run to the bound)")
            #expect(turns == Self.paperFolding(folds: k), "fold \(k) turn sequence")
        }
    }

    // MARK: Universal turmite — Fibonacci

    /// Counter value: digits run north from the base cell, least significant
    /// lowest; c (2) = 1, b (1) = 0, blank ends the number.
    static func counter(_ sim: Simulator, baseX: Int32, baseY: Int32) -> Int {
        var value = 0
        var k: Int32 = 0
        while true {
            let symbol = sim.symbol(at: cell(baseX, baseY + 1 + k))
            if symbol == 0 { return value }
            if symbol == 2 { value += 1 << k }
            k += 1
        }
    }

    @Test func universalTurmiteComputesFibonacci() throws {
        let (sim, preset) = try Self.simulator("turk-fibonacci")
        func counters() -> [Int] {
            [(10, -1), (13, -2), (16, -3), (19, -4)].map { Self.counter(sim, baseX: $0.0, baseY: $0.1) }
        }
        #expect(counters() == [0, 1, 1, 0], "the paper's initial values")
        // Iteration boundaries (the instruction pointer back at instruction 1).
        var boundaries: [(UInt64, [Int])] = [
            (12_562, [8, 13, 13, 0]), (20_228, [13, 21, 21, 0]), (52_318, [34, 55, 55, 0]),
            (135_810, [89, 144, 144, 0]),
        ]
        if !TestSupport.isDebug {
            boundaries += [(924_098, [610, 987, 987, 0]), (10_231_296, [6_765, 10_946, 10_946, 0])]
        }
        for (step, expected) in boundaries {
            Self.run(sim, to: step)
            #expect(counters() == expected, "step \(step)")
            #expect(sim.heads.first?.position == cell(8, -8) && sim.heads.first?.direction == .east)
        }
        // Figure 21 to the step: c1 = 21, c2 = c3 = 34, head at (1, −17) heading west.
        let fresh = try Self.simulator("turk-fibonacci").0
        Self.run(fresh, to: 32_524)
        #expect([(10, -1), (13, -2), (16, -3), (19, -4)].map { Self.counter(fresh, baseX: $0.0, baseY: $0.1) } == [21, 34, 34, 0])
        #expect(fresh.heads.first?.position == cell(1, -17) && fresh.heads.first?.direction == .west && fresh.heads.first?.state == 8)
        #expect(preset.landmarks.contains { $0.name == "Fig. 21" && $0.step == 32_524 })
    }

    // MARK: Universal constructor — RL simulator

    /// The simulated vant's black cells: b (1) or its primed twin k (10)
    /// where the forearm passes, in the half-plane above the arm row.
    static func simulatedBlack(_ sim: Simulator) -> Set<CellCoord> {
        var black: Set<CellCoord> = []
        for y in Int32(-25)...60 {
            for x in Int32(20)...110 {
                let s = sim.symbol(at: cell(x, y))
                if s == 1 || s == 10 { black.insert(cell(x, y)) }
            }
        }
        return black
    }

    static func langtonBlack(after steps: Int) throws -> Set<CellCoord> {
        let rl = try Simulator(rule: ruleString("RL"))
        rl.step(steps)
        var black: Set<CellCoord> = []
        for y in Int32(-30)...30 {
            for x in Int32(-30)...30 where rl.symbol(at: cell(x, y)) == 1 {
                black.insert(cell(x + 47, y + 1))
            }
        }
        return black
    }

    @Test func constructorSimulatesLangtonsVant() throws {
        let (sim, preset) = try Self.simulator("turk-rl-simulator")
        // Simulated step n completes at engine step T(n); the simulated
        // cells equal a real RL run shifted by (+47, +1), identity orientation.
        for (engineStep, simulated) in [(UInt64(350), 1), (79_841, 184), (158_519, 368), (201_641, 472)] {
            Self.run(sim, to: engineStep)
            #expect(Self.simulatedBlack(sim) == (try Self.langtonBlack(after: simulated)), "simulated step \(simulated)")
        }
        #expect(preset.landmarks.contains { $0.name == "Fig. 2a (368)" && $0.step == 158_519 })
        // The run ends by design: the highway runs the vant off the 26-cell
        // base and the turmite halts on an undefined entry.
        Self.run(sim, to: 4_815_109)
        #expect(sim.isDead)
        #expect(sim.stepCount == 4_815_109)
        #expect(sim.drainEvents().contains {
            if case .headHalted(_, 4_815_109, .undefinedEntry) = $0 { return true }
            return false
        })
    }

    // MARK: SIR (acceptance H's engine half)

    static func census(_ sim: Simulator) -> (s: Int, i: Int, r: Int, c: Int) {
        var s = 0, i = 0, r = 0, c = 0
        for head in sim.heads {
            switch head.state {
            case 1: c += 1
            case 2: s += 1
            case 3: r += 1
            default: i += 1
            }
        }
        return (s, i, r, c)
    }

    @Test func sirSweepAndDieOut() throws {
        let (sweep, _) = try Self.simulator("turk-sir-sweep")
        sweep.attachDetectors(.standard)
        #expect(sweep.heads.count == 4_053)
        #expect(Self.census(sweep) == (3_811, 20, 0, 222))
        Self.run(sweep, to: 137)
        #expect(Self.census(sweep) == (1_596, 799, 1_436, 222), "peak infection")
        Self.run(sweep, to: 571)
        #expect(Self.census(sweep) == (0, 0, 3_831, 222), "burnt out")
        // The growth series carries the same census for the chart (its
        // geometric schedule samples before 571, late in the burn-out).
        let last = try #require(sweep.growthSeries.last)
        #expect(last.headsByState.count == 8)
        #expect(last.headsByState.reduce(0, +) == 4_053)
        #expect(last.headsByState[0] == 222 && last.headsByState[2] >= 3_800)
        // The sampled peak sits within a few steps of the true one (799 at 137).
        let sampledPeak = sweep.growthSeries.map { $0.headsByState[3...].reduce(0, +) }.max() ?? 0
        #expect(sampledPeak >= 780 && sampledPeak <= 799, "the chart's peak: \(sampledPeak)")

        let (dieOut, _) = try Self.simulator("turk-sir-dieout")
        #expect(dieOut.heads.count == 4_106)
        #expect(Self.census(dieOut) == (1_225, 2, 0, 2_879))
        Self.run(dieOut, to: 40)
        #expect(Self.census(dieOut).i == 0, "fizzled")
        Self.run(dieOut, to: 58)
        #expect(Self.sim_dCells(dieOut) == 0, "sterile")
        #expect(Self.census(dieOut) == (1_222, 0, 5, 2_879))
    }

    static func sim_dCells(_ sim: Simulator) -> Int { sim.stats.nonBlankCellCounts[3] }
}
