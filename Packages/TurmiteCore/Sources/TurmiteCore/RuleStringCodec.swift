/// Parse failure with position and reason (SPEC.md §2.4: "precise errors").
public struct RuleParseError: Error, Hashable, Sendable {
    /// Character offset into the input text.
    public var offset: Int
    public var reason: String

    public init(offset: Int, reason: String) {
        self.offset = offset
        self.reason = reason
    }
}

/// Rule strings — SPEC.md §2.3: letters over {L,R,F,B}, with Turk 2025's
/// `(…)` transient-prefix notation, e.g. `RL`, `RRLL`, `RF`, `(B)RL`.
public enum RuleStringCodec {
    /// Parses a rule string. Case-insensitive on input; canonical form is
    /// uppercase with the prefix parenthesised.
    public static func parse(_ text: String) throws -> MachineRule {
        let (turns, transientCount) = try parseLetters(text)
        return try MachineRule.ruleString(turns: turns, transientCount: transientCount)
    }

    /// The letters/prefix split, without building the machine.
    public static func parseLetters(_ text: String) throws -> (turns: [Turn], transientCount: Int) {
        var turns: [Turn] = []
        var transientCount = 0
        var inPrefix = false
        var sawPrefix = false
        var offset = 0

        for ch in text {
            defer { offset += 1 }
            if ch.isWhitespace { continue }
            switch ch {
            case "(":
                guard !sawPrefix, turns.isEmpty else {
                    throw RuleParseError(
                        offset: offset,
                        reason: "'(' is only allowed once, at the start of the rule string")
                }
                inPrefix = true
                sawPrefix = true
            case ")":
                guard inPrefix else {
                    throw RuleParseError(offset: offset, reason: "')' without matching '('")
                }
                guard !turns.isEmpty else {
                    throw RuleParseError(offset: offset, reason: "empty '()' prefix")
                }
                inPrefix = false
                transientCount = turns.count
            default:
                guard let turn = Turn(letter: ch) else {
                    throw RuleParseError(
                        offset: offset,
                        reason: "'\(ch)' is not a rule-string letter (expected L, R, F, or B)")
                }
                // §4.1's K ≤ 256: a positioned error at the 257th letter
                // rather than the initialiser's untyped one (review F048).
                guard turns.count < 256 else {
                    throw RuleParseError(
                        offset: offset, reason: "a rule string may have at most 256 letters")
                }
                turns.append(turn)
            }
        }
        if inPrefix {
            throw RuleParseError(offset: offset, reason: "unterminated '(' prefix")
        }
        guard !turns.isEmpty else {
            throw RuleParseError(offset: 0, reason: "empty rule string")
        }
        guard turns.count > transientCount else {
            throw RuleParseError(
                offset: offset,
                reason: "the '(…)' prefix must leave at least one cycling letter")
        }
        return (turns, transientCount)
    }

    /// Canonical text for a rule-string machine, or nil if the rule is not
    /// one (§2.3: `format(parse(…))` canonicalises).
    public static func format(_ rule: MachineRule) -> String? {
        guard let (turns, k) = rule.ruleStringForm else { return nil }
        return format(turns: turns, transientCount: k)
    }

    public static func format(turns: [Turn], transientCount k: Int) -> String {
        let letters = turns.map { String($0.letter) }
        if k == 0 { return letters.joined() }
        return "(" + letters[0..<k].joined() + ")" + letters[k...].joined()
    }
}

/// Ant numbering — one scheme, resolved by the Gale book (SPEC.md §2.3).
///
/// Number a mirror pair by the word starting with R (bit 1). Reflect
/// an L-leading word by swapping L and R first. Stewart uses binary,
/// while Propp uses decimal. RRLL is 1100 in binary and 12 in decimal
/// (Gale 1998, ch. 13).
public enum AntNumber {
    /// The ant number of a plain {L,R} rule string, or nil if the rule is not
    /// one. `isMirrorTwin` is true when the string is the L-leading twin (its
    /// bits were complemented to reach the canonical leading-1 numeral).
    /// Decimal value provided for strings of ≤ 62 letters.
    public static func of(_ rule: MachineRule) -> (decimal: Int?, binary: String, isMirrorTwin: Bool)? {
        guard let turns = rule.plainRuleStringTurns,
            turns.allSatisfy({ $0 == .left || $0 == .right })
        else { return nil }
        var bits = turns.map { $0 == .right ? Character("1") : Character("0") }
        let isMirrorTwin = bits[0] == "0"
        if isMirrorTwin {
            bits = bits.map { $0 == "1" ? "0" : "1" }
        }
        let binary = String(bits)
        let decimal = bits.count <= 62 ? Int(binary, radix: 2) : nil
        return (decimal, binary, isMirrorTwin)
    }

    /// Builds the canonical (bit 1 = R) twin for a decimal ant number ≥ 1.
    public static func rule(decimal: Int) throws -> MachineRule {
        guard decimal >= 1 else {
            throw RuleParseError(offset: 0, reason: "ant numbers start at 1")
        }
        return try rule(binary: String(decimal, radix: 2))
    }

    /// Builds the canonical twin from a binary numeral (leading 1 required —
    /// ant numbers are canonicalised to a leading 1, §2.3).
    public static func rule(binary: String) throws -> MachineRule {
        let bits = binary.filter { !$0.isWhitespace }
        guard !bits.isEmpty, bits.allSatisfy({ $0 == "0" || $0 == "1" }) else {
            throw RuleParseError(offset: 0, reason: "not a binary numeral")
        }
        guard bits.first == "1" else {
            throw RuleParseError(
                offset: 0, reason: "ant numerals are canonicalised to a leading 1")
        }
        let turns = bits.map { $0 == "1" ? Turn.right : Turn.left }
        return try MachineRule.ruleString(turns: turns, transientCount: 0)
    }
}
