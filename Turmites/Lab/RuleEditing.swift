import Foundation
import TurmiteCore

/// The §6.1 editors' working copy: value-typed editing operations over a
/// `MachineRule`, each producing a valid rule (clamping references when
/// states/symbols are removed).
struct RuleDraft: Equatable {
    private(set) var rule: MachineRule

    init(rule: MachineRule) {
        self.rule = rule
    }

    var stringForm: (turns: [Turn], transientCount: Int)? { rule.ruleStringForm }

    // MARK: Rule-string operations (§6.1 rule-string editor)

    /// Chip tap: cycles L → R → F → B → L at one position.
    mutating func cycleLetter(at index: Int) {
        guard let form = stringForm, form.turns.indices.contains(index) else { return }
        var turns = form.turns
        let transient = form.transientCount
        let cycle: [Turn] = [.left, .right, .forward, .back]
        let current = cycle.firstIndex(of: turns[index]) ?? 0
        turns[index] = cycle[(current + 1) % cycle.count]
        if let next = try? MachineRule.ruleString(turns: turns, transientCount: transient) {
            rule = next
        }
    }

    /// Symbol-count stepper (§6.1: 2…16 in the UI; 1 allowed for "R"-class).
    mutating func setStringSymbolCount(_ count: Int) {
        guard var (turns, transient) = stringForm, count >= 1, count <= 16 else { return }
        while turns.count < count { turns.append(.right) }
        while turns.count > count { turns.removeLast() }
        transient = min(transient, turns.count - 1)
        if let next = try? MachineRule.ruleString(turns: turns, transientCount: transient) {
            rule = next
        }
    }

    /// `(…)` transient-prefix length (§2.3).
    mutating func setTransientCount(_ k: Int) {
        guard let (turns, _) = stringForm, k >= 0, k < turns.count else { return }
        if let next = try? MachineRule.ruleString(turns: turns, transientCount: k) {
            rule = next
        }
    }

    // MARK: Table operations (§6.1 vant/turmite table editor)

    mutating func setEntry(state: Int, symbol: Int, entry: RuleEntry) {
        // Per-axis bounds: a table-wide index check let symbol ≥ K land in
        // the next state's row (review F244).
        guard (1...rule.stateCount).contains(state), (0..<rule.symbolCount).contains(symbol)
        else { return }
        var table = rule.table
        let index = (state - 1) * rule.symbolCount + symbol
        guard table.indices.contains(index) else { return }
        table[index] = entry
        if let next = try? MachineRule(
            stateCount: rule.stateCount, symbolCount: rule.symbolCount, table: table)
        {
            rule = next
        }
    }

    mutating func addState() {
        guard rule.stateCount < 32 else { return }
        var table = rule.table
        table.append(
            contentsOf: (0..<rule.symbolCount).map { _ in
                RuleEntry.turn(.forward, write: 0, next: 1)
            })
        if let next = try? MachineRule(
            stateCount: rule.stateCount + 1, symbolCount: rule.symbolCount, table: table)
        {
            rule = next
        }
    }

    mutating func removeState() {
        guard rule.stateCount > 1 else { return }
        let newStates = rule.stateCount - 1
        var table = Array(rule.table.prefix(newStates * rule.symbolCount))
        table = table.map { Self.clamp($0, states: newStates, symbols: rule.symbolCount) }
        if let next = try? MachineRule(
            stateCount: newStates, symbolCount: rule.symbolCount, table: table)
        {
            rule = next
        }
    }

    mutating func addSymbol() {
        guard rule.symbolCount < 64 else { return }
        var table: [RuleEntry] = []
        for state in 0..<rule.stateCount {
            let row = rule.table[
                state * rule.symbolCount..<(state + 1) * rule.symbolCount]
            table.append(contentsOf: row)
            table.append(.turn(.forward, write: 0, next: UInt8(state + 1)))
        }
        if let next = try? MachineRule(
            stateCount: rule.stateCount, symbolCount: rule.symbolCount + 1, table: table)
        {
            rule = next
        }
    }

    /// The symbol floor: 2 for an authored table (QUESTIONS.md Q7 pins
    /// K = 1 to single-letter rule strings only — review F297), 1 for a
    /// rule string.
    var minimumSymbolCount: Int { rule.ruleStringForm != nil ? 1 : 2 }

    mutating func removeSymbol() {
        guard rule.symbolCount > minimumSymbolCount else { return }
        let newSymbols = rule.symbolCount - 1
        var table: [RuleEntry] = []
        for state in 0..<rule.stateCount {
            let row = rule.table[
                state * rule.symbolCount..<(state * rule.symbolCount + newSymbols)]
            table.append(
                contentsOf: row.map {
                    Self.clamp($0, states: rule.stateCount, symbols: newSymbols)
                })
        }
        if let next = try? MachineRule(
            stateCount: rule.stateCount, symbolCount: newSymbols, table: table)
        {
            rule = next
        }
    }

    /// Clamps write-symbol / state references after a removal.
    private static func clamp(_ entry: RuleEntry, states: Int, symbols: Int) -> RuleEntry {
        guard case .turn(let turn) = entry.action else { return entry }
        var spawn = entry.spawn
        if let s = spawn, Int(s.state) > states {
            spawn = SpawnSpec(turn: s.turn, state: UInt8(states))
        }
        return .turn(
            turn,
            write: min(entry.writeSymbol, UInt8(symbols - 1)),
            next: min(entry.nextState, UInt8(states)),
            spawn: spawn)
    }

    // MARK: Text and randomise

    /// Parses any §2.4 text form into the draft; returns an error message
    /// (1-based character positions in the field's own text).
    mutating func setText(_ text: String) -> String? {
        do {
            rule = try RuleText.detect(text).rule
            return nil
        } catch let error as RuleParseError {
            return "Character \(error.offset + 1): \(error.reason)"
        } catch {
            return "\(error)"
        }
    }

    mutating func randomise(constraints: RandomRuleConstraints, seed: UInt64) {
        var rng = SplitMix64(seed: seed)
        // nil only for constraints that admit no nontrivial rule; the tab's
        // steppers never produce those, so the draft simply stays put.
        if let random = MachineRule.random(constraints: constraints, using: &rng) {
            rule = random
        }
    }
}
