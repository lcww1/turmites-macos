import Testing
import TurmiteCore
@testable import TurmitesLogic

/// The §6.1 editors' working copy (fix phase Batch 5, report §3's app
/// unit-test question): the rule-string stepper keeps the cycle's re-entry
/// point, and the table editor's clamps always leave a valid rule.
@Suite struct RuleDraftTests {
    @Test func stringSymbolStepperKeepsTheCycle() throws {
        var draft = RuleDraft(rule: try RuleStringCodec.parse("RRLL"))
        draft.setStringSymbolCount(3)
        #expect(RuleText.format(draft.rule) == "RRL")
        var rl = RuleDraft(rule: try RuleStringCodec.parse("RL"))
        rl.setStringSymbolCount(3)
        #expect(RuleText.format(rl.rule) == "RLR")
        rl.setStringSymbolCount(2)
        #expect(RuleText.format(rl.rule) == "RL")
    }

    @Test func transientPrefixRoundTrips() throws {
        var draft = RuleDraft(rule: try RuleText.detect("(B)RL").rule)
        #expect(draft.stringForm?.transientCount == 1)
        draft.setTransientCount(0)
        #expect(RuleText.format(draft.rule) == "BRL")
        draft.setTransientCount(1)
        #expect(RuleText.format(draft.rule) == "(B)RL")
    }

    /// Removing a symbol or a state from a table draft clamps every entry
    /// that referenced it: the result is a valid rule the codec round-trips.
    @Test func tableStepperClampsStayValid() throws {
        var draft = RuleDraft(rule: try RuleTableCodec.parse("Rb1 Lc2 Fa1 / Ra2 Lb1 Fc2"))
        #expect(draft.rule.stateCount == 2 && draft.rule.symbolCount == 3)
        draft.removeSymbol()
        #expect(draft.rule.symbolCount == 2)
        draft.removeState()
        #expect(draft.rule.stateCount == 1)
        for state in 1...draft.rule.stateCount {
            for symbol in 0..<draft.rule.symbolCount {
                let entry = draft.rule.entry(state: UInt8(state), symbol: UInt8(symbol))
                #expect(Int(entry.writeSymbol) < draft.rule.symbolCount)
                #expect(Int(entry.nextState) >= 1 && Int(entry.nextState) <= draft.rule.stateCount)
            }
        }
        let text = RuleText.format(draft.rule)
        #expect(try RuleText.detect(text).rule == draft.rule)
        draft.addState()
        draft.addSymbol()
        #expect(draft.rule.stateCount == 2 && draft.rule.symbolCount == 3)
        #expect(try RuleText.detect(RuleText.format(draft.rule)).rule == draft.rule)
    }

    /// F244: a symbol at or past K is refused, never written into the next
    /// state's row.
    @Test func setEntryRefusesOutOfRangeAxes() throws {
        var draft = RuleDraft(rule: try RuleTableCodec.parse("Rb1 La2 / Lb2 Ra1"))
        let before = draft.rule
        draft.setEntry(state: 1, symbol: 2, entry: .halt)
        #expect(draft.rule == before, "symbol K lands nowhere")
        draft.setEntry(state: 3, symbol: 0, entry: .halt)
        #expect(draft.rule == before, "state N + 1 lands nowhere")
        draft.setEntry(state: 2, symbol: 0, entry: .halt)
        #expect(RuleText.format(draft.rule) == "Rb1 La2 / H Ra1")
    }

    /// F297 (Q7): the table editor's symbol floor is 2; a single-letter rule
    /// string is the one K = 1 form.
    @Test func removeSymbolFloorsAuthoredTablesAtTwo() throws {
        var table = RuleDraft(rule: try RuleTableCodec.parse("Rb1 La2 / Lb2 Ra1"))
        #expect(table.minimumSymbolCount == 2)
        table.removeSymbol()
        #expect(table.rule.symbolCount == 2, "an authored table never reaches K = 1")
        var string = RuleDraft(rule: try RuleStringCodec.parse("RL"))
        #expect(string.minimumSymbolCount == 1)
        string.removeSymbol()
        #expect(string.rule.symbolCount == 1 && RuleText.format(string.rule) == "R")
    }

    @Test func textCommitRejectsGarbageAndKeepsTheDraft() throws {
        var draft = RuleDraft(rule: try RuleStringCodec.parse("RL"))
        let error = draft.setText("not a rule")
        #expect(error != nil)
        #expect(RuleText.format(draft.rule) == "RL")
        #expect(draft.setText("ant 12") == nil)
        #expect(RuleText.format(draft.rule) == "RRLL")
    }
}
