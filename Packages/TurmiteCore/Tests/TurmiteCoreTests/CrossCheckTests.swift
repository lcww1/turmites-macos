import Foundation
import Testing
@_spi(Testing) import TurmiteCore

/// SPEC.md §11.1 — the keystone property test: random rules across all
/// forms, optimised engine == naïve reference exactly (grid, heads, stats),
/// and the fast path == the general path.
///
/// Budgets are stratified so spawning/multi-head cases stay tractable against
/// the naïve reference (QUESTIONS.md Q1): full scale in release builds,
/// trimmed in debug for iteration speed.
@Suite struct CrossCheckTests {
    struct Scale {
        let singleRules: Int
        let singleSteps: Int
        let multiRules: Int
        let multiSteps: Int
        let spawnRules: Int
        let spawnSteps: Int

        static var current: Scale {
            #if DEBUG
                Scale(
                    singleRules: 24, singleSteps: 4_000,
                    multiRules: 8, multiSteps: 1_000,
                    spawnRules: 8, spawnSteps: 500)
            #else
                Scale(
                    singleRules: 120, singleSteps: 100_000,
                    multiRules: 40, multiSteps: 20_000,
                    spawnRules: 40, spawnSteps: 10_000)
            #endif
        }
    }

    // MARK: Random configuration generation

    struct Config {
        let rule: MachineRule
        let heads: [Head]
        let cells: [CellCoord: UInt8]
        let topology: Topology
        let headCap: Int
    }

    private func randomTopology(_ rng: inout SplitMix64, torusChance: Double) -> Topology {
        if Double(rng.next() >> 11) * 0x1p-53 < torusChance {
            return .torus(
                width: Int.random(in: 8...40, using: &rng),
                height: Int.random(in: 8...40, using: &rng))
        }
        return .infinite
    }

    private func randomCells(_ rng: inout SplitMix64, symbolCount: Int) -> [CellCoord: UInt8] {
        var cells: [CellCoord: UInt8] = [:]
        guard symbolCount > 1 else { return cells }
        for _ in 0..<Int.random(in: 0...40, using: &rng) {
            let p = cell(
                Int32.random(in: -10...10, using: &rng), Int32.random(in: -10...10, using: &rng))
            cells[p] = UInt8(Int.random(in: 1..<symbolCount, using: &rng))
        }
        return cells
    }

    private func randomHeads(_ rng: inout SplitMix64, count: Int, stateCount: Int) -> [Head] {
        (0..<count).map { i in
            Head(
                id: UInt32(i),
                position: cell(
                    Int32.random(in: -5...5, using: &rng), Int32.random(in: -5...5, using: &rng)),
                direction: Direction.allCases.randomElement(using: &rng)!,
                state: UInt8(Int.random(in: 1...stateCount, using: &rng)))
        }
    }

    private func singleHeadConfig(_ rng: inout SplitMix64) -> Config {
        let flavour = Int.random(in: 0..<4, using: &rng)
        let constraints: RandomRuleConstraints
        switch flavour {
        case 0:
            constraints = RandomRuleConstraints(symbolRange: 2...8, lettersOnly: true)
        case 1:
            constraints = RandomRuleConstraints(stateRange: 1...4, symbolRange: 2...6, reversibleOnly: true)
        case 2:
            constraints = RandomRuleConstraints(
                stateRange: 1...3, symbolRange: 2...5, allowHalt: true, allowUndefined: true)
        default:
            constraints = RandomRuleConstraints(stateRange: 2...4, symbolRange: 2...6)
        }
        let rule = MachineRule.random(constraints: constraints, using: &rng)!
        return Config(
            rule: rule,
            heads: randomHeads(&rng, count: 1, stateCount: rule.stateCount),
            cells: randomCells(&rng, symbolCount: rule.symbolCount),
            topology: randomTopology(&rng, torusChance: 0.2),
            headCap: 1 << 20)
    }

    private func multiHeadConfig(_ rng: inout SplitMix64) -> Config {
        // Undefined entries too (review F094: the general path's
        // halt-before-write for `--` was never cross-checked multi-head).
        let constraints = RandomRuleConstraints(
            stateRange: 1...3, symbolRange: 2...5,
            allowHalt: Bool.random(using: &rng), allowUndefined: Bool.random(using: &rng))
        let rule = MachineRule.random(constraints: constraints, using: &rng)!
        return Config(
            rule: rule,
            heads: randomHeads(
                &rng, count: Int.random(in: 2...16, using: &rng), stateCount: rule.stateCount),
            cells: randomCells(&rng, symbolCount: rule.symbolCount),
            topology: randomTopology(&rng, torusChance: 0.3),
            headCap: 1 << 20)
    }

    private func spawnConfig(_ rng: inout SplitMix64) -> Config {
        let constraints = RandomRuleConstraints(
            stateRange: 2...4, symbolRange: 2...4,
            allowHalt: Bool.random(using: &rng), allowSpawn: true,
            allowUndefined: Bool.random(using: &rng))
        let rule = MachineRule.random(constraints: constraints, using: &rng)!
        return Config(
            rule: rule,
            heads: randomHeads(
                &rng, count: Int.random(in: 1...4, using: &rng), stateCount: rule.stateCount),
            cells: randomCells(&rng, symbolCount: rule.symbolCount),
            topology: randomTopology(&rng, torusChance: 0.3),
            headCap: 64)
    }

    // MARK: State comparison

    private func assertMatches(
        _ reference: ReferenceSimulator, _ simulator: Simulator, context: String
    ) {
        #expect(reference.stepCount == simulator.stepCount, "step count — \(context)")
        #expect(reference.heads == simulator.heads, "heads — \(context)")

        let referenceCells = reference.grid
            .map { (cell: $0.key, symbol: $0.value) }
            .sorted { ($0.cell.y, $0.cell.x) < ($1.cell.y, $1.cell.x) }
        let simulatorCells = simulator.nonBlankCellsSorted()
        #expect(
            referenceCells.count == simulatorCells.count
                && zip(referenceCells, simulatorCells).allSatisfy {
                    $0.cell == $1.cell && $0.symbol == $1.symbol
                },
            "grid — \(context)")

        #expect(reference.currentStats == simulator.stats, "stats — \(context)")
    }

    private func runConfig(_ config: Config, steps: Int, context: String) {
        var reference = ReferenceSimulator(
            rule: config.rule, heads: config.heads, cells: config.cells,
            topology: config.topology, headCap: config.headCap)
        let engine = try! Simulator(
            rule: config.rule, cells: config.cells, heads: config.heads,
            topology: config.topology, headCap: config.headCap)

        reference.step(steps)
        engine.step(steps)
        assertMatches(reference, engine, context: context)

        // Engine events must replay the reference's exactly.
        #expect(reference.events == engine.drainEvents(), "events — \(context)")
    }

    // MARK: The tests

    @Test func singleHeadRulesMatchReference() {
        let scale = Scale.current
        var rng = SplitMix64(seed: 0x51_0001)
        for i in 0..<scale.singleRules {
            runConfig(singleHeadConfig(&rng), steps: scale.singleSteps, context: "single #\(i)")
        }
    }

    @Test func multiHeadRulesMatchReference() {
        let scale = Scale.current
        var rng = SplitMix64(seed: 0x50_0002)
        for i in 0..<scale.multiRules {
            runConfig(multiHeadConfig(&rng), steps: scale.multiSteps, context: "multi #\(i)")
        }
    }

    @Test func spawningRulesMatchReference() {
        let scale = Scale.current
        var rng = SplitMix64(seed: 0x50_0003)
        for i in 0..<scale.spawnRules {
            runConfig(spawnConfig(&rng), steps: scale.spawnSteps, context: "spawn #\(i)")
        }
    }

    /// §11.1: the single-head fast path and the general path agree with each
    /// other exactly.
    @Test func fastPathEqualsGeneralPath() {
        let scale = Scale.current
        var rng = SplitMix64(seed: 0x50_0004)
        for i in 0..<scale.singleRules {
            let config = singleHeadConfig(&rng)
            let fast = try! Simulator(
                rule: config.rule, cells: config.cells, heads: config.heads,
                topology: config.topology, headCap: config.headCap)
            let general = try! Simulator(
                rule: config.rule, cells: config.cells, heads: config.heads,
                topology: config.topology, headCap: config.headCap)
            general.forceGeneralPath = true

            fast.step(scale.singleSteps)
            general.step(scale.singleSteps)
            #expect(fast.digest() == general.digest(), "digest — paths #\(i)")
            #expect(fast.stats == general.stats, "stats — paths #\(i)")
            #expect(fast.drainEvents() == general.drainEvents(), "events — paths #\(i)")
        }
    }
}
