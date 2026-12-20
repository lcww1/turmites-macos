@_spi(Testing) import TurmiteCore

// Shared helpers for TurmiteCoreTests.

enum TestSupport {
    /// True in `swift test` (debug); false under `-c release`. Spec-scale
    /// goldens that take minutes unoptimised gate on this.
    static var isDebug: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }
}

/// Anything that can execute SPEC.md §2.1 steps. The convention-pin and OEIS
/// tests are parameterized over this so they judge the reference stepper and,
/// from 3e on, both optimised engine paths with the same assertions.
protocol SteppingImplementation {
    static var implementationName: String { get }
    init(rule: MachineRule, heads: [Head], cells: [CellCoord: UInt8], topology: Topology, headCap: Int)
    mutating func step(_ n: Int)
    func symbol(at p: CellCoord) -> UInt8
    var liveHeads: [Head] { get }
    var currentStats: SimulationStats { get }
}

extension SteppingImplementation {
    init(rule: MachineRule) {
        self.init(rule: rule, heads: [.initial], cells: [:], topology: .infinite, headCap: 1 << 20)
    }
}

extension ReferenceSimulator: SteppingImplementation {
    static var implementationName: String { "reference" }
    var liveHeads: [Head] { heads }
}

/// The optimised engine on its automatic path choice (fast path when
/// single-head).
final class EngineFastHarness: SteppingImplementation {
    static var implementationName: String { "engine(fast)" }
    let simulator: Simulator

    init(rule: MachineRule, heads: [Head], cells: [CellCoord: UInt8], topology: Topology, headCap: Int) {
        simulator = try! Simulator(
            rule: rule, cells: cells, heads: heads, topology: topology, headCap: headCap)
    }

    func step(_ n: Int) { simulator.step(n) }
    func symbol(at p: CellCoord) -> UInt8 { simulator.symbol(at: p) }
    var liveHeads: [Head] { simulator.heads }
    var currentStats: SimulationStats { simulator.stats }
}

/// The optimised engine forced onto the general multi-head path (§11.1:
/// "single-head fast path and general path also cross-checked against each
/// other").
final class EngineGeneralHarness: SteppingImplementation {
    static var implementationName: String { "engine(general)" }
    let simulator: Simulator

    init(rule: MachineRule, heads: [Head], cells: [CellCoord: UInt8], topology: Topology, headCap: Int) {
        simulator = try! Simulator(
            rule: rule, cells: cells, heads: heads, topology: topology, headCap: headCap)
        simulator.forceGeneralPath = true
    }

    func step(_ n: Int) { simulator.step(n) }
    func symbol(at p: CellCoord) -> UInt8 { simulator.symbol(at: p) }
    var liveHeads: [Head] { simulator.heads }
    var currentStats: SimulationStats { simulator.stats }
}

/// Builds a rule-string machine from letters, e.g. `ruleString("RL")` or
/// `ruleString("BRL", transient: 1)` for (B)RL. Test-side convenience; the
/// real text codec (§2.4) is exercised by its own suite.
func ruleString(_ letters: String, transient: Int = 0) -> MachineRule {
    let turns = letters.map { Turn(letter: $0)! }
    return try! MachineRule.ruleString(turns: turns, transientCount: transient)
}

func cell(_ x: Int32, _ y: Int32) -> CellCoord { CellCoord(x: x, y: y) }
