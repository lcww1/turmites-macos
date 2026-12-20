// Properties the engine must expose, not just simulate — SPEC.md §2.6.

/// Badge class for trivial rules (§2.6, after Maldonado et al. 2017 §1).
public enum TrivialityClass: String, Hashable, Codable, Sendable {
    /// All entries turn R (or all L): "trivial: 4-cycle".
    case fourCycle
    /// All entries F: "trivial: straight line forever".
    case straightLine
    /// All entries B: "trivial: 2-cycle".
    case twoCycle
}

extension MachineRule {
    /// Test whether all entries give the same turn (Maldonado et al. 2017, §1).
    public var trivialityClass: TrivialityClass? {
        guard case .turn(let first) = table[0].action else { return nil }
        for entry in table {
            guard case .turn(let t) = entry.action, t == first else { return nil }
        }
        switch first {
        case .right, .left: return .fourCycle
        case .forward: return .straightLine
        case .back: return .twoCycle
        }
    }

    public var isTrivial: Bool { trivialityClass != nil }

    /// The letters of a *plain* (no transient prefix) rule string, or nil.
    var plainRuleStringTurns: [Turn]? {
        guard let (turns, k) = ruleStringForm, k == 0 else { return nil }
        return turns
    }

    /// The Fundamental Theorem of Myrmecology (Bunimovich–Troubetzkoy 1992,
    /// via GPST 1995): an {L,R}-only rule string containing both letters has
    /// an unbounded track. The theorem does not extend to F/B letters, to
    /// transient prefixes, or to general vants/turmites — and that hypothesis
    /// is sharp (Gale 1998 ch. 10's gray-cell counterexample), so the badge
    /// appears exactly where the hypothesis holds (§2.6).
    public var isProvablyUnbounded: Bool {
        guard let turns = plainRuleStringTurns else { return false }
        var sawL = false, sawR = false
        for t in turns {
            switch t {
            case .left: sawL = true
            case .right: sawR = true
            case .forward, .back: return false
            }
        }
        return sawL && sawR
    }

    /// Recurrent bilateral symmetry criterion from GPST (1995, §4).
    /// The cyclic string must use both turns and every run must have even length.
    public var hasEvenRunLength: Bool {
        guard let turns = plainRuleStringTurns else { return false }
        guard turns.allSatisfy({ $0 == .left || $0 == .right }) else { return false }
        let n = turns.count
        guard let runStart = (0..<n).first(where: { turns[$0] != turns[(($0 + n) - 1) % n] })
        else { return false } // single cyclic run: only one letter present
        // Walk the cyclic runs starting from a run boundary.
        var i = runStart
        repeat {
            var length = 0
            let letter = turns[i]
            while turns[i] == letter {
                length += 1
                i = (i + 1) % n
                if i == runStart { break }
            }
            if length % 2 != 0 { return false }
        } while i != runStart
        return true
    }

    /// Reduce a repeated word to its shortest period, retaining the same
    /// path after reducing symbols modulo that period (Propp in Gale 1998, p. 94).
    /// Returns nil for a primitive word or a rule outside this family.
    public var repetitionReduction: String? {
        guard let turns = plainRuleStringTurns else { return nil }
        let n = turns.count
        for p in 1..<n where n % p == 0 {
            if (p..<n).allSatisfy({ turns[$0] == turns[$0 % p] }) {
                return RuleStringCodec.format(turns: Array(turns[0..<p]), transientCount: 0)
            }
        }
        return nil
    }

    /// Reversibility (§2.6): a table without H, undefined entries, or spawns
    /// is reversible iff (s, c) ↦ (s′, c′) is a bijection on S × Q. {L,R}
    /// rule-string vants always qualify (Stewart 1994 sidebar). H, spawn, or
    /// undefined entries ⇒ algebraic reversal unavailable.
    public var isReversible: Bool {
        var seen = Set<UInt32>()
        seen.reserveCapacity(table.count)
        for entry in table {
            guard case .turn = entry.action, entry.spawn == nil else { return false }
            let image = UInt32(entry.nextState) << 16 | UInt32(entry.writeSymbol)
            if !seen.insert(image).inserted { return false }
        }
        return true
    }
}
