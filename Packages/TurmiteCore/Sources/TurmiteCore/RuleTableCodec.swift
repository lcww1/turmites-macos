/// Table-form rule text — SPEC.md §2.4 (Turk 2025's published notation):
/// one row per state, one entry per symbol, entries `<action><symbol><state>`
/// (e.g. `Rb1` = turn Right, write b, go to state 1). Actions R, L, F, B;
/// `H` alone for halt; `--` for an undefined entry; spawn suffix `[t s]`
/// (e.g. `Rb1[L2]`). Rows separated by `/` (or newlines) in text form.
/// Symbols a…z then A…Z (52 via letters), `#` + exactly two hex digits
/// (`#34` = symbol 52) beyond — QUESTIONS.md Q10; states are 1-based integers.
public enum RuleTableCodec {
    // MARK: Symbol characters

    /// Symbol index → canonical text: letters below 52, `#` + exactly two hex
    /// digits beyond (QUESTIONS.md Q10 — the fixed width keeps `R#3f2`
    /// unambiguous where greedy decimal digits would swallow the state).
    public static func symbolText(_ symbol: UInt8) -> String {
        let n = Int(symbol)
        if n < 26 { return String(Character(UnicodeScalar(UInt8(97 + n)))) }  // a…z
        if n < 52 { return String(Character(UnicodeScalar(UInt8(65 + n - 26)))) }  // A…Z
        let hex = "0123456789abcdef".map { $0 }
        return "#\(hex[n >> 4])\(hex[n & 15])"
    }

    static func symbolValue(letter: Character) -> Int? {
        guard let ascii = letter.asciiValue else { return nil }
        switch ascii {
        case 97...122: return Int(ascii - 97)  // a…z → 0…25
        case 65...90: return Int(ascii - 65) + 26  // A…Z → 26…51
        default: return nil
        }
    }

    // MARK: Parsing

    public static func parse(_ text: String) throws -> MachineRule {
        var scanner = Scanner(text)
        var rows: [[RuleEntry]] = []
        var entryOffsets: [[Int]] = []
        var row: [RuleEntry] = []
        var offsets: [Int] = []

        func endRow(at offset: Int) throws {
            guard !row.isEmpty else { return }
            if let first = rows.first, first.count != row.count {
                throw RuleParseError(
                    offset: offset,
                    reason: "row \(rows.count + 1) has \(row.count) entries; expected \(first.count)")
            }
            rows.append(row)
            entryOffsets.append(offsets)
            row = []
            offsets = []
        }

        while true {
            scanner.skipHorizontalWhitespace()
            guard let ch = scanner.peek() else { break }
            // "\r\n" is one Character: a CRLF table never split its rows (F046).
            if ch == "/" || ch == "\n" || ch == "\r" || ch == "\r\n" {
                try endRow(at: scanner.offset)
                scanner.advance()
                continue
            }
            let entryStart = scanner.offset
            offsets.append(entryStart)
            row.append(try parseEntry(&scanner))
        }
        try endRow(at: scanner.offset)

        guard !rows.isEmpty else {
            throw RuleParseError(offset: 0, reason: "empty rule table")
        }
        let stateCount = rows.count
        let symbolCount = rows[0].count
        // §4.1's bounds (N ≤ 255, K ≤ 256) as POSITIONED errors: the
        // initialiser's RuleValidationError escaped `RuleText.detect`
        // untyped — no whitespace offset fix-up, no rule-string fallback,
        // and the Rule tab printed the enum case (review F048).
        guard stateCount <= 255 else {
            throw RuleParseError(
                offset: entryOffsets[255][0], reason: "a table may have at most 255 states")
        }
        guard symbolCount <= 256 else {
            throw RuleParseError(
                offset: entryOffsets[0][256], reason: "a row may have at most 256 entries")
        }

        // Range-check with positions before handing to MachineRule.
        for (r, rowEntries) in rows.enumerated() {
            for (c, entry) in rowEntries.enumerated() {
                let offset = entryOffsets[r][c]
                if case .turn = entry.action {
                    if Int(entry.writeSymbol) >= symbolCount {
                        throw RuleParseError(
                            offset: offset,
                            reason:
                                "write symbol '\(symbolText(entry.writeSymbol))' is outside this table's \(symbolCount) symbols")
                    }
                    if entry.nextState < 1 || Int(entry.nextState) > stateCount {
                        throw RuleParseError(
                            offset: offset,
                            reason: "next state \(entry.nextState) is outside 1…\(stateCount)")
                    }
                    if let spawn = entry.spawn, spawn.state < 1 || Int(spawn.state) > stateCount {
                        throw RuleParseError(
                            offset: offset,
                            reason: "spawn state \(spawn.state) is outside 1…\(stateCount)")
                    }
                }
            }
        }
        return try MachineRule(
            stateCount: stateCount, symbolCount: symbolCount, table: Array(rows.joined()))
    }

    private static func parseEntry(_ scanner: inout Scanner) throws -> RuleEntry {
        let start = scanner.offset

        // `--` — undefined (blank) entry.
        if scanner.peek() == "-" {
            scanner.advance()
            guard scanner.peek() == "-" else {
                throw RuleParseError(offset: start, reason: "expected '--' for an undefined entry")
            }
            scanner.advance()
            return .undefined
        }

        guard let actionChar = scanner.peek() else {
            throw RuleParseError(offset: start, reason: "expected an entry")
        }

        // `H` alone — halt. A complete entry: no write, no state, no spawn
        // (QUESTIONS.md Q5).
        if actionChar == "H" || actionChar == "h" {
            scanner.advance()
            if scanner.peek() == "[" {
                throw RuleParseError(
                    offset: scanner.offset,
                    reason: "'H' is a complete entry — halting heads cannot spawn")
            }
            return .halt
        }

        guard let turn = Turn(letter: actionChar) else {
            throw RuleParseError(
                offset: start,
                reason: "'\(actionChar)' is not an action (expected R, L, F, B, H, or --)")
        }
        scanner.advance()

        let write = try parseSymbol(&scanner, context: "write symbol")
        let next = try parseState(&scanner, context: "next state")
        var spawn: SpawnSpec?
        if scanner.peek() == "[" {
            scanner.advance()
            scanner.skipHorizontalWhitespace()
            guard let spawnTurnChar = scanner.peek(),
                let spawnTurn = Turn(letter: spawnTurnChar)
            else {
                throw RuleParseError(
                    offset: scanner.offset, reason: "expected a spawn turn letter (R, L, F, or B)")
            }
            scanner.advance()
            scanner.skipHorizontalWhitespace()
            let spawnState = try parseState(&scanner, context: "spawn state")
            scanner.skipHorizontalWhitespace()
            guard scanner.peek() == "]" else {
                throw RuleParseError(offset: scanner.offset, reason: "expected ']' to close the spawn")
            }
            scanner.advance()
            spawn = SpawnSpec(turn: spawnTurn, state: spawnState)
        }
        return .turn(turn, write: write, next: next, spawn: spawn)
    }

    private static func parseSymbol(_ scanner: inout Scanner, context: String) throws -> UInt8 {
        guard let ch = scanner.peek() else {
            throw RuleParseError(offset: scanner.offset, reason: "expected a \(context)")
        }
        if ch == "#" {
            scanner.advance()
            var value = 0
            for _ in 0..<2 {
                guard let digit = scanner.peek(), let hex = digit.hexDigitValue else {
                    throw RuleParseError(
                        offset: scanner.offset,
                        reason: "expected exactly two hex digits after '#' (e.g. #34 for symbol 52)")
                }
                value = value << 4 | hex
                scanner.advance()
            }
            return UInt8(value)
        }
        guard let value = symbolValue(letter: ch) else {
            throw RuleParseError(
                offset: scanner.offset,
                reason: "'\(ch)' is not a \(context) (expected a…z, A…Z, or #nn)")
        }
        scanner.advance()
        return UInt8(value)
    }

    private static func parseState(_ scanner: inout Scanner, context: String) throws -> UInt8 {
        let value = try parseNumber(&scanner, context: context)
        guard value >= 1, value <= 255 else {
            throw RuleParseError(offset: scanner.offset, reason: "\(context) must be 1…255")
        }
        return UInt8(value)
    }

    private static func parseNumber(_ scanner: inout Scanner, context: String) throws -> Int {
        var digits = ""
        while let ch = scanner.peek(), ch.isNumber {
            digits.append(ch)
            scanner.advance()
        }
        guard let value = Int(digits) else {
            throw RuleParseError(offset: scanner.offset, reason: "expected a \(context)")
        }
        return value
    }

    // MARK: Formatting

    /// Canonical single-line text: entries space-separated, rows ` / `.
    public static func format(_ rule: MachineRule) -> String {
        (0..<rule.stateCount).map { state in
            (0..<rule.symbolCount).map { symbol in
                format(entry: rule.table[state * rule.symbolCount + symbol])
            }.joined(separator: " ")
        }.joined(separator: " / ")
    }

    public static func format(entry: RuleEntry) -> String {
        switch entry.action {
        case .halt: return "H"
        case .undefined: return "--"
        case .turn(let t):
            var text = "\(t.letter)\(symbolText(entry.writeSymbol))\(entry.nextState)"
            if let spawn = entry.spawn {
                text += "[\(spawn.turn.letter)\(spawn.state)]"
            }
            return text
        }
    }

    // MARK: Scanner

    private struct Scanner {
        private let chars: [Character]
        private(set) var offset = 0

        init(_ text: String) {
            chars = Array(text)
        }

        func peek() -> Character? {
            offset < chars.count ? chars[offset] : nil
        }

        mutating func advance() {
            offset += 1
        }

        mutating func skipHorizontalWhitespace() {
            while let ch = peek(), ch == " " || ch == "\t" {
                advance()
            }
        }
    }
}
