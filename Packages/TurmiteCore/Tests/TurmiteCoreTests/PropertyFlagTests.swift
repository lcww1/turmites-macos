import Testing
import TurmiteCore

/// SPEC.md §11.7 — property flags of §2.6.
@Suite struct PropertyFlagTests {
    // MARK: Triviality

    @Test func trivialClasses() throws {
        // §2.6 badge classes: R/L → 4-cycle, F → straight line, B → 2-cycle.
        #expect(ruleString("R").trivialityClass == .fourCycle)
        #expect(ruleString("RR").trivialityClass == .fourCycle)
        #expect(ruleString("LLL").trivialityClass == .fourCycle)
        #expect(ruleString("F").trivialityClass == .straightLine)
        #expect(ruleString("FF").trivialityClass == .straightLine)
        #expect(ruleString("B").trivialityClass == .twoCycle)
        #expect(ruleString("BB").trivialityClass == .twoCycle)
        // Constant action across a multi-state table is trivial too
        // (Maldonado: turning direction independent of the symbol).
        let constant = try RuleTableCodec.parse("Rb2 Ra2 / Ra1 Rb1")
        #expect(constant.trivialityClass == .fourCycle)

        #expect(!ruleString("RL").isTrivial)
        #expect(!ruleString("RF").isTrivial)
        let halting = try RuleTableCodec.parse("Rb1 H")
        #expect(!halting.isTrivial)
    }

    // MARK: Unboundedness (Fundamental Theorem of Myrmecology)

    @Test func provablyUnboundedExactlyForLRStringsWithBothLetters() throws {
        #expect(ruleString("RL").isProvablyUnbounded)
        #expect(ruleString("RRLL").isProvablyUnbounded)
        #expect(ruleString("LLRRLL").isProvablyUnbounded)
        // Hypothesis is sharp (§2.6): single letter, F/B letters, transient
        // prefixes, and non-rule-string machines are all excluded.
        #expect(!ruleString("R").isProvablyUnbounded)
        #expect(!ruleString("LL").isProvablyUnbounded)
        #expect(!ruleString("RF").isProvablyUnbounded)
        #expect(!ruleString("RLB").isProvablyUnbounded)
        #expect(!ruleString("BRL", transient: 1).isProvablyUnbounded)  // (B)RL
        // Cohen's gray-cell vant `Rb1 La1 Fg1`-style: L/R plus a pass-through
        // third symbol — a vant, not a rule string; no badge.
        let grayCell = try RuleTableCodec.parse("Rb1 La1 Fc1")
        #expect(!grayCell.isProvablyUnbounded)
        let spiral = try RuleTableCodec.parse("Lb1 Fa2 / Rb1 Rb1")
        #expect(!spiral.isProvablyUnbounded)
    }

    // MARK: Even run-length (GPST §4)

    /// Independent oracle: some rotation starts at a run boundary and splits
    /// into all-even linear runs. Different algorithm from the shipped one.
    private func evenRunLengthOracle(_ letters: [Character]) -> Bool {
        let n = letters.count
        guard Set(letters).count == 2 else { return false }
        for r in 0..<n {
            let rotated = (0..<n).map { letters[($0 + r) % n] }
            guard rotated[0] != rotated[n - 1] else { continue }
            var runLengths: [Int] = []
            var current = 1
            for i in 1..<n {
                if rotated[i] == rotated[i - 1] {
                    current += 1
                } else {
                    runLengths.append(current)
                    current = 1
                }
            }
            runLengths.append(current)
            return runLengths.allSatisfy { $0 % 2 == 0 }
        }
        return false
    }

    @Test func evenRunLengthExhaustiveThroughSix() {
        // §11.7: exactly GPST's list within n ≤ 6 — the rotations of RRLL at
        // n = 4 and the six 6-letter strings numbered 33, 39, 48, 51, 57, 60,
        // with mirrors/rotations, per the cyclic definition.
        var flagged: [Int: Set<String>] = [:]
        for n in 1...6 {
            for bits in 0..<(1 << n) {
                let letters = (0..<n).map { bits >> ($0) & 1 == 1 ? Character("R") : Character("L") }
                let text = String(letters)
                let rule = ruleString(text)
                let expected = evenRunLengthOracle(letters)
                #expect(rule.hasEvenRunLength == expected, "cyclic run parity of \(text)")
                if rule.hasEvenRunLength {
                    flagged[n, default: []].insert(text)
                }
            }
        }
        #expect(flagged[1] == nil && flagged[2] == nil && flagged[3] == nil && flagged[5] == nil)
        // One necklace at n = 4 (mirrors of RRLL are its own rotations):
        // RRLL, RLLR, LLRR, LRRL — carrying ant numbers 12 and 9.
        #expect(flagged[4] == ["RRLL", "RLLR", "LLRR", "LRRL"])
        // n = 6: the rotations of RRRRLL and RRLLLL (mirror-closed), 12 strings.
        #expect(flagged[6]?.count == 12)

        // Every flagged string's ant number lands in GPST's published sets
        // (§11.7's list — LLRR/LRRL are ants 12/9; the six 6-letter numbers).
        let expectedNumbers: [Int: Set<Int>] = [4: [9, 12], 6: [33, 39, 48, 51, 57, 60]]
        for (n, strings) in flagged {
            let numbers = Set(strings.compactMap { AntNumber.of(ruleString($0))?.decimal })
            #expect(numbers == expectedNumbers[n], "ant numbers at n = \(n)")
        }

        // F/B letters and prefixes never qualify.
        #expect(!ruleString("RRFF").hasEvenRunLength)
        #expect(!ruleString("RRLL", transient: 2).hasEvenRunLength)
    }

    // MARK: Repetition reduction (Propp)

    @Test func repetitionReduction() {
        #expect(ruleString("RLRL").repetitionReduction == "RL")  // ant 10 → ant 2
        #expect(ruleString("RRLRRL").repetitionReduction == "RRL")
        #expect(ruleString("RRRR").repetitionReduction == "R")
        #expect(ruleString("LFLF").repetitionReduction == "LF")
        #expect(ruleString("RL").repetitionReduction == nil)
        #expect(ruleString("RRLL").repetitionReduction == nil)
        #expect(ruleString("R").repetitionReduction == nil)
        #expect(ruleString("BRLBRL", transient: 1).repetitionReduction == nil)  // prefixed: excluded
    }

    // MARK: Reversibility

    @Test func reversibilityMatrix() throws {
        // {L,R} rule strings always reversible (Stewart 1994 sidebar) — and
        // F/B strings too: the write cycle is a bijection.
        for text in ["RL", "LR", "R", "RRLL", "RRLR", "RF", "RRF"] {
            #expect(ruleString(text).isReversible, "\(text) reversible")
        }
        // (B)RL is NOT algebraically reversible: symbols 0 and 2 both write 1,
        // so (s,c) ↦ (s′,c′) is not injective — prefixed strings fall back to
        // the undo ring (§4.4).
        #expect(!ruleString("BRL", transient: 1).isReversible)
        // Bijective 2-state tables are reversible; a duplicated image is not.
        #expect(try RuleTableCodec.parse("Rb2 La2 / Fb1 Ba1").isReversible)
        #expect(try RuleTableCodec.parse("Rb2 La1 / Fa2 Bb1").isReversible)
        #expect(try !RuleTableCodec.parse("Rb2 La2 / Fb1 Bb1").isReversible)
        // H, spawn, undefined, or a non-injective write map all break it.
        #expect(try !RuleTableCodec.parse("Rb1 H").isReversible)
        #expect(try !RuleTableCodec.parse("Rb1[L1] La1").isReversible)
        #expect(try !RuleTableCodec.parse("Rb1 --").isReversible)
        #expect(try !RuleTableCodec.parse("Rb1 Rb1").isReversible)
    }

    @Test func randomReversibleRulesAreReversible() {
        var rng = SplitMix64(seed: 0xDEAD_BEEF)
        let constraints = RandomRuleConstraints(
            stateRange: 1...4, symbolRange: 2...6, reversibleOnly: true)
        for _ in 0..<50 {
            let rule = MachineRule.random(constraints: constraints, using: &rng)!
            #expect(rule.isReversible)
            #expect(!rule.isTrivial)
        }
    }

    @Test func randomLettersOnlyRulesAreRuleStrings() {
        var rng = SplitMix64(seed: 123)
        let constraints = RandomRuleConstraints(symbolRange: 2...8, lettersOnly: true)
        for _ in 0..<50 {
            let rule = MachineRule.random(constraints: constraints, using: &rng)!
            #expect(rule.isProvablyUnbounded)  // both letters guaranteed
            #expect(!rule.isTrivial)
        }
    }
}
