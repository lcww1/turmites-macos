/// Constraints for `MachineRule.random` — SPEC.md §4.6: "nontrivial;
/// states/symbols bounds; {L,R}-only option; reversible-only option;
/// spawn/halt allowed toggles". Undefined-entry toggle added for §11.1's
/// cross-check coverage of the halt-on-undefined semantics.
public struct RandomRuleConstraints: Hashable, Codable, Sendable {
    public var stateRange: ClosedRange<Int>
    public var symbolRange: ClosedRange<Int>
    /// Generate a plain {L,R} rule string.
    public var lettersOnly: Bool
    /// Generated table's (s,c) → (s′,c′) map is a bijection; excludes
    /// halt/spawn/undefined.
    public var reversibleOnly: Bool
    public var allowHalt: Bool
    public var allowSpawn: Bool
    public var allowUndefined: Bool

    public init(
        stateRange: ClosedRange<Int> = 1...1,
        symbolRange: ClosedRange<Int> = 2...4,
        lettersOnly: Bool = false,
        reversibleOnly: Bool = false,
        allowHalt: Bool = false,
        allowSpawn: Bool = false,
        allowUndefined: Bool = false
    ) {
        self.stateRange = stateRange
        self.symbolRange = symbolRange
        self.lettersOnly = lettersOnly
        self.reversibleOnly = reversibleOnly
        self.allowHalt = allowHalt
        self.allowSpawn = allowSpawn
        self.allowUndefined = allowUndefined
    }
}

extension MachineRule {
    /// A random nontrivial machine within `constraints`, deterministic for a
    /// given RNG state (§4.3: determinism is absolute; seeds are stored).
    /// nil when 256 candidates were all trivial — certain for a 1×1 table,
    /// which has no nontrivial rule at all — or when the constraints admit
    /// no table (empty or inverted ranges); never a trap (review F054).
    public static func random(
        constraints: RandomRuleConstraints, using rng: inout SplitMix64
    ) -> MachineRule? {
        guard constraints.stateRange.lowerBound >= 1, constraints.stateRange.upperBound <= 255,
            constraints.symbolRange.lowerBound >= 1, constraints.symbolRange.upperBound <= 256,
            !constraints.lettersOnly || constraints.symbolRange.upperBound >= 2
        else { return nil }
        for _ in 0..<256 {
            let candidate = generate(constraints: constraints, using: &rng)
            if !candidate.isTrivial { return candidate }
        }
        return nil
    }

    // Every draw is derived from SplitMix64 words with the package's own
    // fixed mapping — the 53-bit trick RandomRegion and RandomHeads use —
    // never through the standard library's `Int.random(using:)` / `shuffle`
    // / `randomElement`, whose word-to-value mapping is an implementation
    // detail that has changed before: a saved random-scope survey or a
    // remembered Rule-tab seed must enumerate the same rules on every
    // toolchain (review F053). The derivation is pinned by goldens
    // (CodecTests / SurveyTests); changing it is a document-format change.

    /// Uniform in 0..<n.
    @inline(__always)
    static func uniform(_ n: Int, using rng: inout SplitMix64) -> Int {
        precondition(n > 0)
        return min(n - 1, Int(Double(rng.next() >> 11) * 0x1p-53 * Double(n)))
    }

    @inline(__always)
    private static func uniform(in range: ClosedRange<Int>, using rng: inout SplitMix64) -> Int {
        range.lowerBound + uniform(range.count, using: &rng)
    }

    @inline(__always)
    private static func randomTurn(using rng: inout SplitMix64) -> Turn {
        Turn.allCases[uniform(Turn.allCases.count, using: &rng)]
    }

    private static func generate(
        constraints c: RandomRuleConstraints, using rng: inout SplitMix64
    ) -> MachineRule {
        if c.lettersOnly {
            let n = uniform(in: max(2, c.symbolRange.lowerBound)...c.symbolRange.upperBound, using: &rng)
            var turns = (0..<n).map { _ in rng.next() >> 63 == 1 ? Turn.right : Turn.left }
            if turns.allSatisfy({ $0 == turns[0] }) {
                // Guarantee both letters (also guarantees nontriviality).
                let i = uniform(n, using: &rng)
                turns[i] = turns[i] == .right ? .left : .right
            }
            return try! MachineRule.ruleString(turns: turns)
        }

        let states = uniform(in: c.stateRange, using: &rng)
        let symbols = uniform(in: c.symbolRange, using: &rng)

        if c.reversibleOnly {
            // A bijection on S × Q: Fisher–Yates over all (state, symbol)
            // images, on the package mapping.
            var images: [(state: UInt8, symbol: UInt8)] = []
            for s in 1...states {
                for q in 0..<symbols {
                    images.append((UInt8(s), UInt8(q)))
                }
            }
            var i = images.count - 1
            while i > 0 {
                let j = uniform(i + 1, using: &rng)
                images.swapAt(i, j)
                i -= 1
            }
            let table = images.map { image in
                RuleEntry.turn(randomTurn(using: &rng), write: image.symbol, next: image.state)
            }
            return try! MachineRule(stateCount: states, symbolCount: symbols, table: table)
        }

        var table: [RuleEntry] = []
        for _ in 0..<(states * symbols) {
            let roll = Double(rng.next() >> 11) * 0x1p-53
            if c.allowHalt, roll < 0.05 {
                table.append(.halt)
            } else if c.allowUndefined, roll >= 0.05, roll < 0.10 {
                table.append(.undefined)
            } else {
                var spawn: SpawnSpec?
                if c.allowSpawn, Double(rng.next() >> 11) * 0x1p-53 < 0.10 {
                    spawn = SpawnSpec(
                        turn: randomTurn(using: &rng),
                        state: UInt8(uniform(in: 1...states, using: &rng)))
                }
                table.append(
                    .turn(
                        randomTurn(using: &rng),
                        write: UInt8(uniform(symbols, using: &rng)),
                        next: UInt8(uniform(in: 1...states, using: &rng)),
                        spawn: spawn))
            }
        }
        return try! MachineRule(stateCount: states, symbolCount: symbols, table: table)
    }
}
