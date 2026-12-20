import Foundation

/// Unified rule-text handling — SPEC.md §2.4: "paste-detection tries table
/// form, rule string, then both ant numberings."
public enum RuleText {
    /// Which textual form a detection succeeded with.
    public enum DetectedForm: Hashable, Sendable {
        case table
        case ruleString
        case antDecimal(Int)
        case antBinary(String)
    }

    public struct Detection: Sendable {
        public var rule: MachineRule
        public var form: DetectedForm
        /// Other readings of the same text (e.g. a 0/1 digit string is
        /// primarily Stewart binary but also has a Propp decimal reading —
        /// QUESTIONS.md Q9). The UI can offer these later.
        public var alternates: [(MachineRule, DetectedForm)] = []

        public init(rule: MachineRule, form: DetectedForm) {
            self.rule = rule
            self.form = form
        }
    }

    /// Tries table form, then rule string, then ant numberings (§2.4).
    /// Throws the *table* parse error if nothing matches and the text looks
    /// like a table (contains a digit — a rule string never does, so its
    /// diagnosis cannot be the right one; review F049), else whichever
    /// error refers further into the text. Error offsets refer to the
    /// ORIGINAL text (leading whitespace re-added).
    public static func detect(_ text: String) throws -> Detection {
        let leading = text.prefix(while: \.isWhitespace).count
        do {
            return try detectTrimmed(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch var error as RuleParseError {
            error.offset += leading
            throw error
        }
    }

    private static func detectTrimmed(_ trimmed: String) throws -> Detection {
        guard !trimmed.isEmpty else {
            throw RuleParseError(offset: 0, reason: "empty rule text")
        }

        // Ant numbering, explicit "ant N" form (always decimal — Propp's usage).
        if trimmed.lowercased().hasPrefix("ant") {
            let digits = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
            guard let n = Int(digits), n >= 1 else {
                throw RuleParseError(
                    offset: 3, reason: "expected a decimal ant number after 'ant'")
            }
            var detection = Detection(rule: try AntNumber.rule(decimal: n), form: .antDecimal(n))
            // A 0/1-only decimal like "ant 1100" also has a Stewart binary reading.
            if digits.count > 1, digits.allSatisfy({ $0 == "0" || $0 == "1" }),
                digits.first == "1",
                let alt = try? AntNumber.rule(binary: String(digits))
            {
                detection.alternates.append((alt, .antBinary(String(digits))))
            }
            return detection
        }

        // Bare digits: all 0/1 with ≥ 2 digits and a leading 1 reads as
        // Stewart binary first (QUESTIONS.md Q9 — the leading-1 qualifier
        // is Q9's own; a 0-leading string is not a canonical numeral and
        // falls through to the decimal reading, review F274); anything
        // else decimal.
        if trimmed.allSatisfy(\.isNumber) {
            if trimmed.count > 1, trimmed.first == "1",
                trimmed.allSatisfy({ $0 == "0" || $0 == "1" }),
                let binary = try? AntNumber.rule(binary: trimmed)
            {
                var detection = Detection(rule: binary, form: .antBinary(trimmed))
                if let n = Int(trimmed), let alt = try? AntNumber.rule(decimal: n) {
                    detection.alternates.append((alt, .antDecimal(n)))
                }
                return detection
            }
            guard let n = Int(trimmed), n >= 1 else {
                throw RuleParseError(offset: 0, reason: "not a valid ant number")
            }
            return Detection(rule: try AntNumber.rule(decimal: n), form: .antDecimal(n))
        }

        // Table form first (§2.4's order): "RL" fails table parse (no state
        // digits) and falls through to the rule-string reading.
        let tableError: RuleParseError
        do {
            return Detection(rule: try RuleTableCodec.parse(trimmed), form: .table)
        } catch let error as RuleParseError {
            tableError = error
        }
        do {
            return Detection(rule: try RuleStringCodec.parse(trimmed), form: .ruleString)
        } catch let error as RuleParseError {
            // A digit anywhere means the text was a table attempt: "RB1"
            // (write symbol B = 27 out of range) used to report "'1' is not
            // a rule-string letter" because that error sat further along
            // (review F049). Otherwise prefer whichever error refers further
            // into the text — almost always the more informative diagnosis.
            if trimmed.contains(where: \.isNumber) { throw tableError }
            throw tableError.offset >= error.offset ? tableError : error
        }
    }

    /// The preferred display text for a rule: its rule string when it is one,
    /// else canonical table text (lossless, bidirectional — §2.4).
    public static func format(_ rule: MachineRule) -> String {
        RuleStringCodec.format(rule) ?? RuleTableCodec.format(rule)
    }
}
