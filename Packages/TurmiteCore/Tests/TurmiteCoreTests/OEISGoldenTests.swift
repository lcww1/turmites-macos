import Testing
import TurmiteCore

/// Compare the blank-plane RL walk with The On-Line Encyclopedia of
/// Integer Sequences, A255938, Arkadiusz Wesolowski (2015).
/// https://oeis.org/A255938 · https://creativecommons.org/licenses/by-sa/4.0/
/// The attribution and share-alike terms concern the numeric excerpt below.
@Suite struct OEISGoldenTests {
    /// A255938, first 30 terms, reformatted as a Swift array. See THIRD_PARTY_NOTICES.md.
    static let a255938: [Int] = [
        0, 1, 2, 3, 4, 3, 4, 5, 6, 7, 6, 7, 8, 9, 10, 9, 8, 7, 6, 7,
        6, 7, 8, 9, 10, 9, 10, 11, 12, 13,
    ]

    @Test func langtonNonBlankCellCountsMatchA255938() {
        for var sim in TestImplementations.all(rule: ruleString("RL")) {
            var counts: [Int] = [sim.currentStats.nonBlankCellCount]
            for _ in 1...29 {
                sim.step(1)
                counts.append(sim.currentStats.nonBlankCellCount)
            }
            #expect(counts == Self.a255938, "A255938 mismatch")
        }
    }
}
