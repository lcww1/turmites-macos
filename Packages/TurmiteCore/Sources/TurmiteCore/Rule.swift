// The machine model — SPEC.md §2.1 (Turk 2025 §3): a machine is (N, K, F),
// F : S × Q → {R, L, F, B, H} × S × Q, optionally extended per entry with a
// spawn [t s]. Blank (undefined) entries are representable; a head reaching
// one halts with a "hit undefined entry" event.

/// What a table entry does when its (state, symbol) pair is read.
public enum RuleAction: Hashable, Codable, Sendable {
    /// Turn by `Turn`, write a symbol, adopt a state (the normal case).
    case turn(Turn)
    /// Halt: the head is removed — no write, no move (§2.1 phase 2, step 1).
    case halt
    /// Blank table entry. A head reaching one halts and the engine emits a
    /// "hit undefined entry" event — a signal, not a crash (§2.1).
    case undefined
}

/// Spawn extension `[t s]` (Turk 2025 §4.3): create a new head this step,
/// turning `turn` relative to the parent's start-of-step direction and
/// starting in state `state`.
public struct SpawnSpec: Hashable, Codable, Sendable {
    public var turn: Turn
    /// 1-based state of the new head.
    public var state: UInt8

    public init(turn: Turn, state: UInt8) {
        self.turn = turn
        self.state = state
    }
}

/// One table entry. For `.halt` and `.undefined` actions the write/state/spawn
/// fields are pinned to zero values (QUESTIONS.md Q5: `H` is a complete entry;
/// halting heads never write, change state, or spawn).
public struct RuleEntry: Hashable, Codable, Sendable {
    public var action: RuleAction
    /// Symbol written this step (meaningful only for `.turn`).
    public var writeSymbol: UInt8
    /// 1-based next state (meaningful only for `.turn`).
    public var nextState: UInt8
    /// Optional spawn (only legal for `.turn`).
    public var spawn: SpawnSpec?

    public static func turn(
        _ turn: Turn, write: UInt8, next: UInt8, spawn: SpawnSpec? = nil
    ) -> RuleEntry {
        RuleEntry(action: .turn(turn), writeSymbol: write, nextState: next, spawn: spawn)
    }

    public static let halt = RuleEntry(action: .halt, writeSymbol: 0, nextState: 1, spawn: nil)
    public static let undefined = RuleEntry(action: .undefined, writeSymbol: 0, nextState: 1, spawn: nil)
}

/// Validation failures for hand-built tables.
public enum RuleValidationError: Error, Equatable, Sendable {
    case stateCountOutOfRange(Int)
    case symbolCountOutOfRange(Int)
    case tableSizeMismatch(expected: Int, actual: Int)
    case writeSymbolOutOfRange(state: Int, symbol: Int)
    case nextStateOutOfRange(state: Int, symbol: Int)
    case spawnStateOutOfRange(state: Int, symbol: Int)
    case spawnOnNonTurnEntry(state: Int, symbol: Int)
    case nonCanonicalHaltEntry(state: Int, symbol: Int)
}

/// A machine (N, K, F) — SPEC.md §4.1.
///
/// Symbols are 0-based (`0` is the blank symbol `a`); states are 1-based.
/// The table is flat: index = (state − 1) * symbolCount + symbol.
public struct MachineRule: Hashable, Codable, Sendable {
    /// N ≥ 1 head states.
    public let stateCount: Int
    /// Number of cell symbols K. SPEC.md §4.1 says 2 ≤ K ≤ 256, but K = 1 is
    /// required for single-letter rule strings like "R" (ant 1) — see
    /// QUESTIONS.md Q7.
    public let symbolCount: Int
    /// Flat table, index = (state − 1) * symbolCount + symbol.
    public let table: [RuleEntry]

    /// True when any entry spawns a head: the head cap then shapes the
    /// trajectory, so a document written by such a rule carries the cap
    /// it ran under (QUESTIONS.md Q29).
    public var canSpawn: Bool { table.contains { $0.spawn != nil } }

    public init(stateCount: Int, symbolCount: Int, table: [RuleEntry]) throws {
        guard stateCount >= 1, stateCount <= 255 else {
            throw RuleValidationError.stateCountOutOfRange(stateCount)
        }
        guard symbolCount >= 1, symbolCount <= 256 else {
            throw RuleValidationError.symbolCountOutOfRange(symbolCount)
        }
        guard table.count == stateCount * symbolCount else {
            throw RuleValidationError.tableSizeMismatch(
                expected: stateCount * symbolCount, actual: table.count)
        }
        for (i, entry) in table.enumerated() {
            let state = i / symbolCount + 1
            let symbol = i % symbolCount
            switch entry.action {
            case .turn:
                guard Int(entry.writeSymbol) < symbolCount else {
                    throw RuleValidationError.writeSymbolOutOfRange(state: state, symbol: symbol)
                }
                guard entry.nextState >= 1, Int(entry.nextState) <= stateCount else {
                    throw RuleValidationError.nextStateOutOfRange(state: state, symbol: symbol)
                }
                if let spawn = entry.spawn {
                    guard spawn.state >= 1, Int(spawn.state) <= stateCount else {
                        throw RuleValidationError.spawnStateOutOfRange(state: state, symbol: symbol)
                    }
                }
            case .halt, .undefined:
                guard entry.spawn == nil else {
                    throw RuleValidationError.spawnOnNonTurnEntry(state: state, symbol: symbol)
                }
                guard entry.writeSymbol == 0, entry.nextState == 1 else {
                    throw RuleValidationError.nonCanonicalHaltEntry(state: state, symbol: symbol)
                }
            }
        }
        self.stateCount = stateCount
        self.symbolCount = symbolCount
        self.table = table
    }

    /// The entry for (1-based state, 0-based symbol).
    @inlinable
    public func entry(state: UInt8, symbol: UInt8) -> RuleEntry {
        table[(Int(state) - 1) * symbolCount + Int(symbol)]
    }

    /// Builds the single-state machine for a rule string (SPEC.md §2.3).
    ///
    /// `turns` are the string's letters in order; the first `transientCount`
    /// are the parenthesised prefix. Pinned general semantics (§2.3): a string
    /// of n letters with the first k parenthesised has n symbols; each
    /// transient symbol i < k writes symbol i + 1; the remaining n − k symbols
    /// cycle, with the last writing symbol k (the cycle re-entry point), never
    /// a transient symbol.
    public static func ruleString(turns: [Turn], transientCount: Int = 0) throws -> MachineRule {
        precondition(!turns.isEmpty, "rule string needs at least one letter")
        precondition(
            transientCount >= 0 && transientCount < turns.count,
            "transient prefix must leave at least one cycling symbol")
        // Checked BEFORE the UInt8 narrowing below: a 257-letter string
        // (RuleText.detect, a 300-digit Stewart numeral from the fuzz
        // alphabet) used to trap on `UInt8(write)` with write = 256 at the
        // last letter, ahead of the initialiser's own range check (review
        // F267 / F048's adjacent trap).
        guard turns.count <= 256 else {
            throw RuleValidationError.symbolCountOutOfRange(turns.count)
        }
        let n = turns.count
        let entries = turns.enumerated().map { i, turn in
            let write = i == n - 1 ? transientCount : i + 1
            return RuleEntry.turn(turn, write: UInt8(write), next: 1)
        }
        return try MachineRule(stateCount: 1, symbolCount: n, table: entries)
    }
}
