import Testing
@testable import TurmitesLogic

/// The default file name of a saved experiment (QUESTIONS.md Q29): name,
/// rule and step, sanitised for the file system, never locale-grouped.
@Suite struct DocumentNamingTests {
    @Test func theFourShapes() {
        #expect(
            DocumentNaming.suggestedFileName(name: "Langton's vant", rule: "RL", step: 11_200)
                == "Langton's vant — RL — step 11200.turmite")
        #expect(
            DocumentNaming.suggestedFileName(name: "Turk's spiral", rule: "Lb1 Fa2 / Rb1 Rb1", step: 0)
                == "Turk's spiral — Lb1 Fa2 - Rb1 Rb1.turmite")
        #expect(
            DocumentNaming.suggestedFileName(
                name: "Universal constructor: RL simulator", rule: "20-state × 18-symbol table",
                step: 158_519)
                == "Universal constructor - RL simulator — 20-state × 18-symbol table — step 158519.turmite")
        #expect(DocumentNaming.suggestedFileName(name: "LRR", rule: "LRR", step: 1_000_000) == "LRR — step 1000000.turmite")
    }

    @Test func sanitising() {
        #expect(DocumentNaming.sanitised("a/b:c") == "a-b -c")
        #expect(DocumentNaming.sanitised("line\nbreak\ttab") == "line break tab")
        #expect(DocumentNaming.sanitised("  spaced   out  ") == "spaced out")
        #expect(DocumentNaming.sanitised("..hidden") == "hidden")
        #expect(DocumentNaming.sanitised("") == "")
        #expect(DocumentNaming.suggestedFileName(name: "", rule: "", step: 0) == "Experiment.turmite")
        #expect(DocumentNaming.suggestedFileName(name: "", rule: "RL", step: 3) == "RL — step 3.turmite")
        #expect(DocumentNaming.suggestedFileName(name: "/", rule: "", step: 0) == "-.turmite")
    }

    @Test func theNameIsCappedOnACharacterBoundary() {
        let ascii = String(repeating: "a", count: 121)
        let named = DocumentNaming.suggestedFileName(name: ascii, rule: "RL", step: 7)
        #expect(named.hasPrefix(String(repeating: "a", count: 120) + " — RL — step 7"))
        #expect(!named.contains(String(repeating: "a", count: 121)))
        let multibyte = String(repeating: "日", count: 70)  // 210 bytes
        let cut = DocumentNaming.truncated(multibyte, toBytes: DocumentNaming.nameByteCap)
        #expect(cut.count == 40 && cut.utf8.count == 120)
        #expect(DocumentNaming.truncated("short", toBytes: 120) == "short")
        #expect(DocumentNaming.truncated("ab cd ef", toBytes: 6) == "ab cd")
    }

    @Test func plainDigitsAndTheSuffix() {
        let named = DocumentNaming.suggestedFileName(name: "x", rule: "y", step: 1_234_567)
        #expect(named == "x — y — step 1234567.turmite")
        #expect(named.hasSuffix(".turmite"))
        #expect(!named.contains(","))
    }
}
