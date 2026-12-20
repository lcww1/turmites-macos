import Foundation
import Testing
import TurmiteCore

/// SPEC.md §9.5 — Survey mode: canonical enumeration, acceptance I's n = 4
/// sanity list, the Propp catalogue at n ≤ 6 (Gale 1998 ch. 13, reproduced
/// end-to-end by the instrument), multi-IC sampling, document round-trip,
/// and pool mechanics. Classification values are engine-measured goldens
/// (the engine is deterministic; wall-clock valves are set high in tests so
/// budgets, not machines, decide the outcome).
@Suite struct SurveyTests {
    /// A budget whose wall-clock valve can never fire.
    static func budget(_ maxSteps: UInt64 = 1_000_000) -> SurveyBudget {
        SurveyBudget(maxSteps: maxSteps, wallClockSeconds: 100_000)
    }

    static func mirror(_ text: String) -> String {
        String(text.map { $0 == "L" ? Character("R") : $0 == "R" ? Character("L") : $0 })
    }

    // MARK: Enumeration

    @Test func lrEnumerationIsCanonicalLFirst() {
        // Keep the L-leading member of each mirror pair (GPST 1995).
        // Through length four there are 1 + 2 + 4 + 8 representatives.
        let items = SurveyRunner.items(
            for: SurveyScope(kind: .exhaustiveLR(minLength: 1, maxLength: 4)))
        #expect(items.count == 15)
        #expect(Set(items.map(\.ruleText)).count == 15)
        for item in items {
            #expect(item.ruleText.first == "L")
            #expect(item.mirrorTwin == Self.mirror(item.ruleText))
            #expect(item.initialConditionIndex == 0)
        }
        #expect(Array(items.map(\.ruleText).prefix(3)) == ["L", "LL", "LR"])
    }

    @Test func lrfbEnumerationListsMirrorPairsOnce() {
        // n = 1: the {L,R} pair collapses to L; F and B are self-mirrors.
        // n = 2: 4 self-mirrors (FF, FB, BF, BB) + 6 pairs from the other 12.
        let items = SurveyRunner.items(
            for: SurveyScope(kind: .exhaustiveLRFB(minLength: 1, maxLength: 2)))
        #expect(items.count == 13)
        for item in items {
            let mirror = Self.mirror(item.ruleText)
            if mirror == item.ruleText {
                #expect(item.mirrorTwin == nil)
            } else {
                #expect(item.ruleText < mirror)
                #expect(item.mirrorTwin == mirror)
            }
        }
    }

    /// F054: a hand-edited random scope's constraints are validated on
    /// decode, and enumeration can never trap even on an unvalidated one.
    @Test func randomConstraintsAreValidated() throws {
        func scope(_ c: RandomRuleConstraints) -> SurveyScope {
            SurveyScope(kind: .random(count: 10, constraints: c, seed: 1))
        }
        let crafted = [
            RandomRuleConstraints(stateRange: 1...1, symbolRange: 1...1),
            RandomRuleConstraints(stateRange: 0...0),
            RandomRuleConstraints(symbolRange: 1...1, lettersOnly: true),
            RandomRuleConstraints(stateRange: 1...300),
            RandomRuleConstraints(symbolRange: 1...4_000),
        ]
        for c in crafted {
            #expect(throws: SurveyScopeError.invalidConstraints) { try scope(c).validate() }
            let document = SurveyDocument(
                scope: scope(c), budget: SurveyBudget(), rows: [],
                createdAt: Date(timeIntervalSince1970: 0))
            #expect(throws: (any Error).self) {
                _ = try SurveyDocument.decode(from: try document.encoded())
            }
            let items = SurveyRunner.items(for: scope(c))
            #expect(items.count <= 10, "enumeration clamps instead of trapping")
        }
        try scope(.init()).validate()
        try scope(RandomRuleConstraints(stateRange: 1...255, symbolRange: 1...256)).validate()
        var rng = SplitMix64(seed: 1)
        #expect(
            MachineRule.random(
                constraints: RandomRuleConstraints(stateRange: 1...1, symbolRange: 1...1),
                using: &rng) == nil, "a 1×1 table is trivial by construction")
        #expect(MachineRule.random(constraints: .init(), using: &rng) != nil)
    }

    @Test func scopeValidationRejectsMalformedDocuments() throws {
        // A hand-edited document must alert, never trap or hang (M8 review).
        let inverted = SurveyScope(kind: .exhaustiveLR(minLength: 9, maxLength: 2))
        #expect(throws: SurveyScopeError.invalidLengths) { try inverted.validate() }
        #expect(throws: SurveyScopeError.invalidLengths) {
            try SurveyScope(kind: .exhaustiveLR(minLength: 1, maxLength: 60)).validate()
        }
        #expect(throws: SurveyScopeError.invalidLengths) {
            try SurveyScope(kind: .exhaustiveLRFB(minLength: 1, maxLength: 9)).validate()
        }
        #expect(throws: SurveyScopeError.countOutOfRange) {
            try SurveyScope(
                kind: .random(count: 1_000_000_000, constraints: .init(), seed: 1)
            ).validate()
        }
        #expect(throws: SurveyScopeError.tooManyInitialConditions) {
            try SurveyScope(
                kind: .exhaustiveLR(minLength: 1, maxLength: 2), extraInitialConditions: 900
            ).validate()
        }
        try SurveyScope(kind: .exhaustiveLR(minLength: 1, maxLength: 8)).validate()

        // Decode refuses a document carrying a malformed scope.
        let bad = SurveyDocument(
            scope: inverted, budget: SurveyBudget(), rows: [],
            createdAt: Date(timeIntervalSince1970: 0))
        #expect(throws: (any Error).self) {
            _ = try SurveyDocument.decode(from: try bad.encoded())
        }

        // And enumeration itself clamps instead of trapping, even
        // unvalidated: the inverted scope collapses to length 2.
        let items = SurveyRunner.items(for: inverted)
        #expect(items.map(\.ruleText) == ["LL", "LR"])
    }

    @Test func budgetDecodingToleratesMissingHeadCap() throws {
        // Format-v1 documents written before maxHeads existed still open.
        let legacy = Data(#"{"maxSteps":1000000,"wallClockSeconds":10}"#.utf8)
        let decoded = try JSONDecoder().decode(SurveyBudget.self, from: legacy)
        #expect(decoded.maxHeads == 1 << 16)
    }

    @Test func randomScopeSamplesWithoutReplacement() {
        // {L,R}-only length-2 strings: a tiny space — a 100-rule request
        // must yield unique rules, not 100 rows with colliding ids.
        let constraints = RandomRuleConstraints(symbolRange: 2...2, lettersOnly: true)
        let items = SurveyRunner.items(
            for: SurveyScope(kind: .random(count: 100, constraints: constraints, seed: 5)))
        #expect(!items.isEmpty)
        #expect(items.count < 100)
        #expect(Set(items.map(\.ruleText)).count == items.count)
    }

    /// F060: a request larger than its space used to brute-force 64×count
    /// draws (6.4M for the UI's 100,000 cap over the two-rule {L,R} length-2
    /// space, seconds on the main actor); the loop now stops once draws
    /// stop finding anything new — with the discovered rules unchanged.
    @Test func saturatedRandomScopeStopsEarly() {
        let constraints = RandomRuleConstraints(symbolRange: 2...2, lettersOnly: true)
        let clock = ContinuousClock()
        var items: [SurveyRunner.Item] = []
        let elapsed = clock.measure {
            items = SurveyRunner.items(
                for: SurveyScope(kind: .random(count: 100_000, constraints: constraints, seed: 5)))
        }
        #expect(Set(items.map(\.ruleText)) == ["LR", "RL"])
        #expect(elapsed < .seconds(1), "\(elapsed)")
        // A small saturated request yields the same rules in the same order.
        let small = SurveyRunner.items(
            for: SurveyScope(kind: .random(count: 100, constraints: constraints, seed: 5)))
        #expect(small.map(\.ruleText) == items.map(\.ruleText))
    }

    /// F060: the runner accepts the work list the caller already built, so
    /// the app enumerates once, off the main actor.
    @Test func runAcceptsAPrecomputedWorkList() async {
        let scope = SurveyScope(kind: .exhaustiveLR(minLength: 2, maxLength: 3))
        let items = SurveyRunner.items(for: scope)
        let rows = await SurveyRunner.run(
            scope: scope, budget: Self.budget(2_000), maxConcurrent: 2, items: Array(items.prefix(3)))
        #expect(rows.map(\.ruleText) == items.prefix(3).map(\.ruleText))
    }

    @Test func randomScopeIsSeededAndReproducible() {
        let constraints = RandomRuleConstraints(stateRange: 1...2, symbolRange: 2...3)
        let scope = SurveyScope(kind: .random(count: 8, constraints: constraints, seed: 42))
        let first = SurveyRunner.items(for: scope)
        #expect(first.count == 8)
        #expect(first == SurveyRunner.items(for: scope))
        let reseeded = SurveyRunner.items(
            for: SurveyScope(kind: .random(count: 8, constraints: constraints, seed: 43)))
        #expect(reseeded.map(\.ruleText) != first.map(\.ruleText))
    }

    @Test func multiICSamplingIsSeededPerRuleAndIndex() {
        // §9.5 multi-IC mode: per rule, m seeded random starts beyond the
        // blank grid; the work list is fully reproducible (seeds included).
        let scope = SurveyScope(
            kind: .exhaustiveLR(minLength: 2, maxLength: 2),
            extraInitialConditions: 2, initialConditionSeed: 7)
        let items = SurveyRunner.items(for: scope)
        #expect(items.count == 6)
        #expect(items.map(\.initialConditionIndex) == [0, 1, 2, 0, 1, 2])
        #expect(items[0].initialCondition == .blank)
        #expect(items[1].initialCondition != items[2].initialCondition)
        #expect(items[1].initialCondition != items[4].initialCondition)
        #expect(items == SurveyRunner.items(for: scope))
    }

    // MARK: Acceptance I (§12 M8; §9.5 sanity list)

    /// An exhaustive n = 4 survey classifies the RRL/LLR family as a highway
    /// (period 18), RRLL/LLRR as recurrent symmetry, all-L/all-R as bounded
    /// cycle 4, and leaves RLL (= LRR's twin, ant 4) unresolved at 10⁶.
    /// The full 15-row table is pinned. Ant 13's period is 384 (Q17 —
    /// engine-measured; Stewart/Gale print 388).
    @Test func acceptanceIExhaustiveN4() async {
        let rows = await SurveyRunner.run(
            scope: SurveyScope(kind: .exhaustiveLR(minLength: 1, maxLength: 4)),
            budget: Self.budget())
        #expect(rows.count == 15)
        let byText = Dictionary(uniqueKeysWithValues: rows.map { ($0.ruleText, $0) })

        for bounded in ["L", "LL", "LLL", "LLLL"] {
            #expect(byText[bounded]?.classification == .boundedCycle(period: 4), "\(bounded)")
            #expect(byText[bounded]?.trackCells == 4, "\(bounded)")
        }
        #expect(
            byText["LR"]?.classification
                == .highway(period: 104, driftX: 2, driftY: -2, onset: 11_264))
        #expect(
            byText["LLR"]?.classification
                == .highway(period: 18, driftX: -1, driftY: -1, onset: 128))
        #expect(
            byText["LLLR"]?.classification
                == .highway(period: 52, driftX: -2, driftY: -2, onset: 256))
        #expect(
            byText["LLRL"]?.classification
                == .highway(period: 384, driftX: 4, driftY: 4, onset: 258_048))
        #expect(
            byText["LLRR"]?.classification
                == .recurrentSymmetry(kind: .mirrorHorizontal, events: 883, lastStep: 424_016))
        #expect(
            byText["LRRL"]?.classification
                == .recurrentSymmetry(kind: .mirrorHorizontal, events: 138, lastStep: 116_916))
        for chaotic in ["LRL", "LRR", "LRLL", "LRRR"] {
            #expect(byText[chaotic]?.classification == .unresolved, "\(chaotic)")
            #expect(byText[chaotic]?.stepsRun == 1_000_000, "\(chaotic)")
        }

        // Ant numbers are the leading-1 canonical numerals (§2.3): the
        // L-first row carries its pair's book number.
        #expect(byText["LR"]?.antNumber == 2)
        #expect(byText["LLR"]?.antNumber == 6)
        #expect(byText["LLRL"]?.antNumber == 13)
        #expect(byText["LLLR"]?.antNumber == 14)
        #expect(byText["LRRL"]?.antNumber == 9)
        #expect(byText["LLRR"]?.antNumber == 12)
        #expect(byText["LR"]?.mirrorTwin == "RL")

        // §2.6 repetition reduction: ant 10 replays ant 2 and behaves
        // identically; the all-L strings reduce to L.
        #expect(byText["LRLR"]?.reducesTo == "LR")
        #expect(byText["LRLR"]?.classification == byText["LR"]?.classification)
        #expect(byText["LRLR"]?.trackCells == byText["LR"]?.trackCells)
        #expect(byText["LL"]?.reducesTo == "L")
        #expect(byText["LR"]?.reducesTo == nil)

        // §9.5 columns: growth exponent separates plane-fillers from
        // bounded rules; the track column matches the landmark run.
        #expect((byText["LLR"]?.growthExponent ?? 0) > 1.5)
        #expect(abs(byText["L"]?.growthExponent ?? 1) < 0.05)
        #expect(byText["LR"]?.trackCells == 210_805)
    }

    // MARK: Propp catalogue (§9.5 catalogue acceptance; Gale 1998 ch. 13)

    /// n = 5–6: ant 27 shows sustained growth (the spiral), ants 30/56/62
    /// are highways, ants 42/54 reduce to ants 2/6, and the n = 6
    /// recurrent-symmetry set is exactly {33, 39, 48, 51, 57, 60}. Release
    /// runs the whole 48-rule space (so "exactly" is proved over all of it);
    /// debug trims to the named catalogue rules plus controls.
    @Test func proppCatalogueN5N6() async {
        var items = SurveyRunner.items(
            for: SurveyScope(kind: .exhaustiveLR(minLength: 5, maxLength: 6)))
        #expect(items.count == 48)
        if TestSupport.isDebug {
            let named: Set<String> = [
                "LLRLL",  // ant 27
                "LLLLR",  // ant 30
                "LRRRRL", "LRRLLL", "LLRRRR", "LLRRLL", "LLLRRL", "LLLLRR",  // 33/39/48/51/57/60
                "LRLRLR", "LLRLLR",  // ants 42/54 (reductions)
                "LLLRRR", "LLLLLR",  // ants 56/62 (highways)
            ]
            items = items.filter { named.contains($0.ruleText) }
        }
        let rows = await withTaskGroup(of: SurveyRow?.self) { group in
            for item in items {
                group.addTask { SurveyRunner.runItem(item, budget: Self.budget()) }
            }
            var collected: [SurveyRow] = []
            for await row in group {
                if let row { collected.append(row) }
            }
            return collected
        }
        #expect(rows.count == items.count)
        func row(_ ant: Int) -> SurveyRow? { rows.first { $0.antNumber == ant } }

        let recurrent = Set(
            rows.compactMap { candidate -> Int? in
                if case .recurrentSymmetry = candidate.classification {
                    return candidate.antNumber
                }
                return nil
            })
        #expect(recurrent == [33, 39, 48, 51, 57, 60])
        for ant in recurrent {
            if case .recurrentSymmetry(let kind, let events, _)? = row(ant)?.classification {
                #expect(kind.isBilateral, "ant \(ant)")
                #expect(events >= 8, "ant \(ant)")
            }
        }
        if case .recurrentSymmetry(_, let events, _)? = row(39)?.classification {
            #expect(events == 1_689)
        }

        #expect(row(30)?.classification == .highway(period: 68, driftX: -2, driftY: -2, onset: 320))
        #expect(row(62)?.classification == .highway(period: 84, driftX: -2, driftY: -2, onset: 384))
        #expect(row(56)?.classification == .highway(period: 38, driftX: 1, driftY: 1, onset: 224))
        #expect(row(54)?.classification == .highway(period: 18, driftX: -1, driftY: -1, onset: 128))
        #expect(row(42)?.classification == .highway(period: 104, driftX: 2, driftY: -2, onset: 11_264))
        #expect(row(54)?.reducesTo == "LLR")
        #expect(row(42)?.reducesTo == "LR")

        // Ant 27, Propp's "sustained growth" spiral: no event at 10⁶ — the
        // largest n = 5 track and a near-linear bbox-area exponent instead.
        #expect(row(27)?.classification == .unresolved)
        #expect(row(27)?.trackCells == 167_850)
        #expect((row(27)?.growthExponent ?? 0) > 0.85)
    }

    // MARK: Documents

    @Test func documentRoundTrip() throws {
        let scope = SurveyScope(
            kind: .exhaustiveLR(minLength: 2, maxLength: 2),
            extraInitialConditions: 1, initialConditionSeed: 9)
        let budget = Self.budget(4_096)
        let rows = SurveyRunner.items(for: scope).compactMap {
            SurveyRunner.runItem($0, budget: budget)
        }
        #expect(rows.count == 4)
        #expect(Set(rows.map(\.id)).count == rows.count)
        let document = SurveyDocument(
            scope: scope, budget: budget, rows: rows,
            createdAt: Date(timeIntervalSince1970: 1_756_000_000))
        let decoded = try SurveyDocument.decode(from: document.encoded())
        #expect(decoded.formatVersion == SurveyDocument.currentFormatVersion)
        #expect(decoded.scope == scope)
        #expect(decoded.budget == budget)
        #expect(decoded.rows == rows)
        #expect(decoded.createdAt == document.createdAt)
    }

    // MARK: Pool mechanics

    @Test func poolPreservesOrderAndReportsProgress() async {
        let scope = SurveyScope(kind: .exhaustiveLR(minLength: 1, maxLength: 3))
        let expected = SurveyRunner.items(for: scope).map(\.ruleText)
        let progress = ProgressLog()
        let rows = await SurveyRunner.run(scope: scope, budget: Self.budget(65_536)) {
            _, done, total in
            progress.record(done: done, total: total)
        }
        // Rows return in the scope's stable order regardless of completion
        // order; every progress callback saw the right total and the count
        // reached it.
        #expect(rows.map(\.ruleText) == expected)
        let (dones, totals) = progress.snapshot()
        #expect(Set(totals) == [7])
        #expect(dones.sorted() == Array(1...7))
    }

    @Test func wallClockValveStopsPathologicalRuns() {
        let item = SurveyRunner.items(
            for: SurveyScope(kind: .exhaustiveLR(minLength: 3, maxLength: 3))
        ).first { $0.ruleText == "LRR" }
        #expect(item != nil)
        guard let item else { return }
        let row = SurveyRunner.runItem(
            item, budget: SurveyBudget(maxSteps: .max, wallClockSeconds: 0.05))
        #expect(row != nil)
        guard let row else { return }
        // Stopped by the valve well short of maxSteps. Chunks are adaptive
        // (start 256, grow while fast), so at least the first chunk ran and
        // the total stays tiny against the effectively unbounded budget.
        #expect(row.stepsRun >= 256)
        #expect(row.stepsRun < 1 << 40)
    }

    @Test func cancellationAbandonsARun() async {
        let item = SurveyRunner.items(
            for: SurveyScope(kind: .exhaustiveLR(minLength: 3, maxLength: 3))
        ).first { $0.ruleText == "LRL" }
        #expect(item != nil)
        guard let item else { return }
        let task = Task.detached {
            SurveyRunner.runItem(
                item, budget: SurveyBudget(maxSteps: .max, wallClockSeconds: 100_000))
        }
        task.cancel()
        let row = await task.value
        #expect(row == nil)
    }
}

/// Progress-callback recorder (`onRow` is @Sendable and fires on pool tasks).
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var dones: [Int] = []
    private var totals: [Int] = []

    func record(done: Int, total: Int) {
        lock.lock()
        defer { lock.unlock() }
        dones.append(done)
        totals.append(total)
    }

    func snapshot() -> ([Int], [Int]) {
        lock.lock()
        defer { lock.unlock() }
        return (dones, totals)
    }
}
