/// The three UI tiers (SPEC.md §2.0, Turk 2025's taxonomy), strictly nested:
/// every rule string is a vant, every vant is a turmite.
public enum RuleForm: Hashable, Sendable {
    /// Single-state machine whose write rule is the symbol cycle (§2.3),
    /// with canonical letters including any `(…)` transient prefix.
    case ruleString(String)
    /// Single-state machine (N = 1) that is not a rule string.
    case vant
    /// Multi-state machine (N ≥ 2).
    case turmite
}

extension MachineRule {
    /// The letters and transient-prefix length if this machine is exactly a
    /// rule-string vant (§2.3): N = 1, every entry a spawn-free turn, writes
    /// i → i+1 for i < n−1, and the last symbol writing the cycle re-entry
    /// point k ∈ 0…n−1 (k = the transient-prefix length).
    public var ruleStringForm: (turns: [Turn], transientCount: Int)? {
        guard stateCount == 1 else { return nil }
        let n = symbolCount
        var turns: [Turn] = []
        turns.reserveCapacity(n)
        for (i, entry) in table.enumerated() {
            guard case .turn(let t) = entry.action, entry.spawn == nil, entry.nextState == 1
            else { return nil }
            if i < n - 1, Int(entry.writeSymbol) != i + 1 { return nil }
            turns.append(t)
        }
        let k = Int(table[n - 1].writeSymbol)
        guard k <= n - 1 else { return nil }
        return (turns, k)
    }

    /// Computed form (§4.1).
    public var form: RuleForm {
        if let (turns, k) = ruleStringForm {
            return .ruleString(RuleStringCodec.format(turns: turns, transientCount: k))
        }
        return stateCount == 1 ? .vant : .turmite
    }
}

extension MachineRule {
    /// A short human description for places that cannot show the full rule
    /// text (title bars, Library cards): the rule string itself when the
    /// machine is one, otherwise its dimensions.
    public var compactDescription: String {
        if let form = ruleStringForm {
            // The canonical text, transient prefix included: bare letters
            // showed "(B)RL" as "BRL", a different machine (review F045).
            // 26 = the old 24-letter budget plus the two parentheses.
            let text = RuleStringCodec.format(turns: form.turns, transientCount: form.transientCount)
            if text.count <= 26 { return text }
        }
        return "\(stateCount)-state × \(symbolCount)-symbol table"
    }
}
