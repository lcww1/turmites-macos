import Foundation
import Testing
@_spi(Testing) @testable import TurmiteCore

/// Fix phase Batch 6 (report §8's remaining confirmed findings, swept by
/// file): the engine pins. Each test names the review id it closes.
@Suite struct Batch6EngineTests {
    // MARK: Codecs (F267, F048, F049, F277)

    /// F267 / F048's adjacent trap: a rule string of more than 256 letters
    /// used to crash in `UInt8(write)` before the initialiser's range check
    /// could throw — pasting 257 letters into the Rule tab killed the app.
    @Test func oversizedRuleStringsThrowInsteadOfTrapping() throws {
        _ = try RuleStringCodec.parse(String(repeating: "R", count: 255) + "L")
        #expect(throws: RuleParseError.self) {
            try RuleStringCodec.parse(String(repeating: "R", count: 257))
        }
        do {
            _ = try RuleText.detect(String(repeating: "R", count: 257))
            Issue.record("expected a parse error")
        } catch let error as RuleParseError {
            #expect(error.offset == 256, "positioned at the 257th letter")
            #expect(error.reason.contains("256"))
        }
        // Every constructor is covered by the initialiser's own guard.
        #expect(throws: RuleValidationError.symbolCountOutOfRange(257)) {
            try MachineRule.ruleString(turns: [Turn](repeating: .right, count: 257))
        }
        // A 300-digit Stewart numeral (the fuzz alphabet reaches it) and a
        // decimal past Int both throw cleanly through the detector.
        let numeral = "1" + String(repeating: "0", count: 299)
        #expect(throws: (any Error).self) { try AntNumber.rule(binary: numeral) }
        #expect(throws: RuleParseError.self) { try RuleText.detect(numeral) }
        #expect(throws: RuleParseError.self) { try RuleText.detect("ant " + numeral) }
    }

    /// F048: §4.1's table bounds surface as positioned parse errors, so the
    /// Rule tab says "Character N: …" instead of printing an enum case.
    @Test func oversizedTablesThrowPositionedErrors() throws {
        let rows = (0..<256).map { _ in "Ra1" }.joined(separator: " / ")
        do {
            _ = try RuleTableCodec.parse(rows)
            Issue.record("expected a parse error")
        } catch let error as RuleParseError {
            #expect(error.reason.contains("255 states"))
            #expect(error.offset == 255 * ("Ra1 / ".count), "anchored at row 256's first entry")
        }
        let row = (0..<257).map { _ in "Ra1" }.joined(separator: " ")
        do {
            _ = try RuleTableCodec.parse(row)
            Issue.record("expected a parse error")
        } catch let error as RuleParseError {
            #expect(error.reason.contains("256 entries"))
            #expect(error.offset == 256 * 4, "anchored at entry 257")
        }
        // Through detect(): still a RuleParseError, never the raw enum.
        #expect(throws: RuleParseError.self) { try RuleText.detect(rows) }
        // The legal maximum parses.
        _ = try RuleTableCodec.parse((0..<255).map { _ in "Ra1" }.joined(separator: " / "))
    }

    /// F049: text with a digit is a table attempt, so the table's diagnosis
    /// wins even when the rule-string error sits further along ("RB1" used
    /// to report "'1' is not a rule-string letter").
    @Test func digitsPreferTheTableDiagnosis() {
        func reason(_ text: String) -> String {
            do {
                _ = try RuleText.detect(text)
                return "parsed"
            } catch let error as RuleParseError {
                return error.reason
            } catch {
                return "\(error)"
            }
        }
        #expect(reason("RB1").contains("write symbol 'B'"))
        #expect(reason("Ra2").contains("next state 2"))
        #expect(reason("Rc1 Rb1").contains("write symbol 'c'"))
        // No digit: the further-offset rule stands (the "   RXL" pin lives
        // in CodecTests.detectionErrorOffsetsSurviveLeadingWhitespace).
        #expect(reason("RXL").contains("not a rule-string letter") || reason("RXL").contains("expected"))
    }

    /// F277: a world holding a symbol the §4.6 grid cannot name fails the
    /// export with the export's own typed error, not a parse position.
    @Test func patternExportRefusesUnrepresentableSymbols() throws {
        let table = (0..<60).map { RuleEntry.turn(.right, write: UInt8(($0 + 1) % 60), next: 1) }
        let rule = try MachineRule(stateCount: 1, symbolCount: 60, table: table)
        let simulator = try Simulator(rule: rule, cells: [cell(3, 3): 55])
        #expect(throws: PatternExportError.symbolNotRepresentable(symbol: 55)) {
            try simulator.patternText()
        }
        let fine = try Simulator(rule: rule, cells: [cell(3, 3): 51])
        #expect(try fine.patternText().contains("Z"))
    }

    // MARK: Random rules (F053)

    /// F053: every seeded draw goes through the package's own 53-bit
    /// mapping, so a saved random-scope survey or a remembered Rule-tab seed
    /// names the same rules on every toolchain. These goldens pin the
    /// derivation; moving them is a document-format change.
    @Test func seededRandomRulesAreToolchainIndependent() {
        func text(_ constraints: RandomRuleConstraints, seed: UInt64) -> String {
            var rng = SplitMix64(seed: seed)
            return RuleText.format(MachineRule.random(constraints: constraints, using: &rng)!)
        }
        #expect(
            text(RandomRuleConstraints(symbolRange: 2...6, lettersOnly: true), seed: 1) == "RRLL")
        #expect(
            text(RandomRuleConstraints(stateRange: 2...3, symbolRange: 2...3, reversibleOnly: true), seed: 2)
                == "Rb2 Rb1 Ba1 / Rc3 La2 Fb3 / Fc1 Ra3 Rc2")
        #expect(
            text(
                RandomRuleConstraints(
                    stateRange: 2...2, symbolRange: 3...3, allowHalt: true, allowSpawn: true,
                    allowUndefined: true), seed: 3) == "Fc1[F2] Bb1 Ra1 / Lc1 Fa2 Ba2")
        // Reproducible: the same seed, the same rule.
        #expect(
            text(RandomRuleConstraints(stateRange: 1...4, symbolRange: 2...8), seed: 99)
                == text(RandomRuleConstraints(stateRange: 1...4, symbolRange: 2...8), seed: 99))
    }

    // MARK: Survey documents (F061, F217, F088)

    /// F061: a document from a later format is refused with the typed
    /// error the .turmite codec raises, instead of a lucky partial decode.
    @Test func surveyDocumentRefusesAFutureFormat() throws {
        let scope = SurveyScope(kind: .exhaustiveLR(minLength: 1, maxLength: 2))
        let document = SurveyDocument(
            scope: scope, budget: SurveyBudget(maxSteps: 100, wallClockSeconds: 10), rows: [],
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        var object = try JSONSerialization.jsonObject(with: document.encoded()) as! [String: Any]
        object["formatVersion"] = SurveyDocument.currentFormatVersion + 1
        let future = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: SurveyDocumentError.unsupportedFormatVersion(SurveyDocument.currentFormatVersion + 1)) {
            try SurveyDocument.decode(from: future)
        }
        // The current version round-trips, with no expected-row count.
        let decoded = try SurveyDocument.decode(from: document.encoded())
        #expect(decoded.expectedRows == nil && !decoded.isPartial)
    }

    /// F217: a document saved mid-run carries the scope's full row count,
    /// so a reader can tell 40 rows of 255 from a finished survey.
    @Test func partialSurveyDocumentsSaySo() throws {
        let scope = SurveyScope(kind: .exhaustiveLR(minLength: 1, maxLength: 3))
        let budget = SurveyBudget(maxSteps: 256, wallClockSeconds: 10)
        let rows = Array(SurveyRunner.items(for: scope).prefix(2)).compactMap {
            SurveyRunner.runItem($0, budget: budget)
        }
        let partial = SurveyDocument(
            scope: scope, budget: budget, rows: rows, createdAt: Date(), expectedRows: 7)
        #expect(partial.isPartial)
        let decoded = try SurveyDocument.decode(from: partial.encoded())
        #expect(decoded.expectedRows == 7 && decoded.isPartial)
        let complete = SurveyDocument(
            scope: scope, budget: budget, rows: rows, createdAt: Date(), expectedRows: 2)
        #expect(!complete.isPartial)
    }

    /// F088: a random scope with halts and spawns actually RUNS — `.halted`
    /// rows land on the death step and a spawning rule stops at the
    /// survey's own head cap.
    @Test func randomScopeRunsClassifyHaltsAndCappedSpawns() async throws {
        let constraints = RandomRuleConstraints(
            stateRange: 2...3, symbolRange: 2...3, allowHalt: true, allowSpawn: true,
            allowUndefined: true)
        let scope = SurveyScope(kind: .random(count: 24, constraints: constraints, seed: 6))
        let budget = SurveyBudget(maxSteps: 2_000, wallClockSeconds: 100_000, maxHeads: 64)
        let rows = await SurveyRunner.run(scope: scope, budget: budget)
        #expect(rows.count == 24)
        let halted = rows.compactMap { row -> (SurveyRow, UInt64)? in
            if case .halted(let step) = row.classification { return (row, step) }
            return nil
        }
        #expect(!halted.isEmpty, "the seeded scope holds halting rules")
        for (row, step) in halted {
            #expect(row.interestingStep == step)
            #expect(row.stepsRun == step, "a halted world stops at its death step")
        }
        // At least one spawning rule saturates the survey cap, never the
        // Lab's 2²⁰ (review F207's premise).
        var capped = 0
        for item in SurveyRunner.items(for: scope) {
            let simulator = try #require(SurveyRunner.makeSimulator(for: item, budget: budget))
            simulator.step(2_000)
            #expect(simulator.heads.count <= 64)
            if simulator.heads.count == 64 { capped += 1 }
        }
        #expect(capped > 0, "a spawning rule reached the survey head cap")
    }

    /// F053: the seeded enumeration of a random scope is itself a golden —
    /// the document stores the seed, and the rows must be re-derivable.
    @Test func randomScopeEnumerationIsPinned() {
        let constraints = RandomRuleConstraints(stateRange: 1...2, symbolRange: 2...3)
        let items = SurveyRunner.items(
            for: SurveyScope(kind: .random(count: 5, constraints: constraints, seed: 1)))
        #expect(
            items.map(\.ruleText) == [
                "Rb2 Ba2 Bb2 / Fb2 La1 Fa1", "Lb2 Ra2 Bc2 / Ba2 La1 La1", "Fb1 Lb1 Bc1", "Fa1 Bb1",
                "Fb1 Lc2 Fa2 / Ra2 Fc2 Rc2",
            ])
    }

    // MARK: Detectors (F022, F023, F030, F036)

    /// F022: a step-back on a colony above the per-head cap keeps the
    /// highway detector suspended — the rings are dropped, but the
    /// suspension is a property of the restored head count.
    @Test func rewindKeepsTheHighwaySuspension() throws {
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        let simulator = try Simulator(rule: rule, headCap: 64)
        simulator.attachDetectors(.standard)
        simulator.step(8)
        #expect(simulator.heads.count > 16)
        #expect(simulator.detectorReadout?.highwayActive == false)
        simulator.stepBack(1)
        #expect(simulator.heads.count > 16)
        #expect(simulator.detectorReadout?.highwayActive == false, "still suspended after the rewind")
        simulator.step(1)
        #expect(simulator.detectorReadout?.highwayActive == false)
    }

    /// F023: the fast path runs the symmetry continuation on every step,
    /// like the general path — a write-free revisit (an identity-write
    /// entry) extends a hold instead of freezing `symmetryLastHold` at the
    /// last change. A 10-state K = 1 rule walks a 40-cell square forever.
    @Test func fastAndGeneralPathsAgreeOnHoldsThroughWriteFreeSteps() throws {
        var table: [RuleEntry] = []
        for state in 1...9 { table.append(.turn(.forward, write: 0, next: UInt8(state + 1))) }
        table.append(.turn(.right, write: 0, next: 1))
        let rule = try MachineRule(stateCount: 10, symbolCount: 1, table: table)
        func holds(forceGeneral: Bool) -> [SymmetryKind: UInt64] {
            let simulator = try! Simulator(rule: rule)
            simulator.forceGeneralPath = forceGeneral
            simulator.attachDetectors(.standard)
            simulator.step(400)
            return simulator.detectorReadout?.symmetryLastHold ?? [:]
        }
        let fast = holds(forceGeneral: false)
        let general = holds(forceGeneral: true)
        #expect(fast == general)
        #expect(fast.count == 5, "a square loop holds every kind")
        #expect(fast.values.allSatisfy { $0 == 400 }, "holds extend through write-free steps: \(fast)")
    }

    /// F030: an absurd `highwayMaxPeriod` neither traps in the capacity
    /// arithmetic nor allocates gigabytes per head.
    @Test func absurdHighwayPeriodsAreClamped() throws {
        for period in [Int.max, Int.max / 3 + 1, 1 << 40, 1 << 30, 0, -5] {
            var options = DetectorOptions()
            options.highwayMaxPeriod = period
            let simulator = try Simulator(rule: ruleString("RL"))
            simulator.attachDetectors(options)
            simulator.step(20_000)
            #expect(simulator.memoryFootprint < 100 << 20, "period \(period): bounded rings")
        }
        // The default still finds RL's highway.
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator.attachDetectors(.standard)
        simulator.step(12_000)
        #expect(simulator.detectorReadout?.highways.map(\.readout.period) == [104])
    }

    /// F036: after a ring-path step-back the track bounding box is the
    /// restored plane's, so the symmetry detector's mirror centre is right
    /// and a symmetric state is re-detected on the way forward. (B)RL is
    /// not reversible (its write map re-enters the cycle) and holds exact
    /// symmetries at 428 / 1,034 / 2,224 (the Library's chips).
    @Test func ringPathRewindRestoresTheDetectorFrame() throws {
        let rule = try RuleStringCodec.parse("(B)RL")
        let simulator = try Simulator(rule: rule)
        #expect(!simulator.usesAlgebraicReversal, "the ring path")
        simulator.attachDetectors(.standard)
        simulator.step(1_600)
        let firstPass = simulator.drainEvents().compactMap { event -> UInt64? in
            if case .symmetryDetected(let step, _) = event { return step }
            return nil
        }
        #expect(firstPass.contains(1_034))
        simulator.stepBack(800)
        #expect(simulator.stepCount == 800)
        let fresh = try Simulator(rule: rule)
        fresh.step(800)
        #expect(simulator.stats.trackBoundingBox == fresh.stats.trackBoundingBox, "the box is the step-800 plane's")
        // Forward through run-to-event: the 1,034 symmetry is found again
        // (the rewound detector legitimately re-announces holds it had
        // forgotten, so earlier events may precede it).
        var replayed: Set<UInt64> = []
        while simulator.stepCount < 1_600 {
            simulator.step(1_600 - Int(simulator.stepCount), stopOnFirstEvent: true)
            for event in simulator.drainEvents() {
                if case .symmetryDetected(let step, _) = event { replayed.insert(step) }
            }
        }
        #expect(replayed.contains(1_034), "\(replayed.sorted())")
    }

    // MARK: Trail ages (F003)

    /// F003: the 32-bit age stamps wrap every 2³² steps, so a cell visited
    /// exactly that long ago read as fresh — at Release Max the whole trail
    /// re-lit in a wave every few minutes. The amortised sweep clamps every
    /// entry older than 2³¹ to a sentinel 2³¹ behind, so the fade saturates.
    @Test func trailAgesNeverWrapIntoFreshVisits() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator.setTrailAges(enabled: true)  // stamps (0, 0) with 1
        simulator.step(100)
        let origin = cell(0, 0)
        let stamped = try #require(TrailAgeTests.age(of: origin, in: simulator))
        #expect(stamped >= 1)
        // Place the run 2³¹ + 2²⁹ steps later, two steps short of a window
        // boundary: the next call crosses it and sweeps the origin's tile
        // (the first plane allocated).
        simulator.stepCount = (1 << 31) + (1 << 29) - 2
        let generationBefore = simulator.generation
        simulator.step(4)
        let current = UInt32(truncatingIfNeeded: simulator.stepCount) &+ 1
        let swept = try #require(TrailAgeTests.age(of: origin, in: simulator))
        #expect(swept == current &- (1 << 31), "clamped to the stale sentinel")
        #expect(current &- swept == 1 << 31)
        // The head's own cell was stamped this call and is untouched.
        let head = simulator.heads[0].position
        #expect(TrailAgeTests.age(of: head, in: simulator) == current)
        // The clamped plane is dirty for the mirror.
        let dirty = simulator.snapshot(dirtySince: generationBefore).dirtyTiles.map(\.origin)
        #expect(dirty.contains(cell(0, 0)))
        // No entry anywhere reads older than 2³¹ once a full pass has run.
        simulator.sweepTrailAgesNow()
        for tile in simulator.snapshot(dirtySince: 0).dirtyTiles {
            for stored in tile.ages ?? [] where stored != 0 {
                #expect(current &- stored <= 1 << 31)
            }
        }
    }

    /// The stale sentinel is never the plane's "never visited" 0: at
    /// `currentAge == 2³¹` exactly, `currentAge − 2³¹` is 0, and a cell
    /// written with it would vanish from the overlay for good (post-batch
    /// review).
    @Test func staleAgeSentinelIsNeverZero() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        simulator.setTrailAges(enabled: true)
        // Stamps from the previous cycle's upper half (stored > 2³¹)…
        simulator.stepCount = (1 << 32) - 5_000
        simulator.step(2_000)
        func stampedCells() -> Int {
            simulator.snapshot(dirtySince: 0).dirtyTiles.reduce(0) { total, tile in
                total + (tile.ages ?? []).filter { $0 != 0 }.count
            }
        }
        let stamped = stampedCells()
        #expect(stamped >= 100, "RL revisits cells; the stamps are distinct cells: \(stamped)")
        // …are older than 2³¹ at currentAge == 2³¹ exactly.
        simulator.stepCount = (1 << 32) + (1 << 31) - 1
        #expect(UInt32(truncatingIfNeeded: simulator.stepCount) &+ 1 == 1 << 31)
        simulator.sweepTrailAgesNow()
        let remaining = stampedCells()
        #expect(remaining == stamped, "\(stamped - remaining) visited cells read as never visited after the sweep")
    }

    /// The torus plane sweeps in slices too, and clearing it is one memset
    /// (F018).
    @Test func torusTrailAgesSweepAndClear() throws {
        let simulator = try Simulator(rule: ruleString("RL"), topology: .torus(width: 200, height: 200))
        simulator.setTrailAges(enabled: true)
        simulator.step(500)
        simulator.stepCount = (1 << 31) + 400
        simulator.step(1)
        simulator.sweepTrailAgesNow()
        let current = UInt32(truncatingIfNeeded: simulator.stepCount) &+ 1
        var clamped = 0
        for tile in simulator.snapshot(dirtySince: 0).dirtyTiles {
            for stored in tile.ages ?? [] where stored != 0 {
                #expect(current &- stored <= 1 << 31)
                if current &- stored == 1 << 31 { clamped += 1 }
            }
        }
        #expect(clamped > 0, "the old visits were clamped")
        _ = simulator.stepBack(1)
        var nonZero = 0
        for tile in simulator.snapshot(dirtySince: 0).dirtyTiles {
            for stored in tile.ages ?? [] where stored != 0 { nonZero += 1 }
        }
        #expect(nonZero == 0, "a rewind clears the torus plane")
    }

    // MARK: Head ids (F311)

    /// F311: the 2³²-th spawn used to trap on `nextHeadID += 1`. The id
    /// space is treated like the head cap — spawns suppressed, one event,
    /// one controller pause — and an undo re-arms it.
    @Test func headIDExhaustionSuppressesSpawnsAndAnnouncesOnce() throws {
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        let simulator = try Simulator(rule: rule, headCap: 4)
        simulator.nextHeadID = .max - 1
        simulator.step(1)
        #expect(simulator.heads.count == 2, "the last id is issued")
        #expect(simulator.heads.map(\.id) == [0, .max - 1])
        #expect(simulator.drainEvents().isEmpty)
        simulator.step(1)
        #expect(simulator.heads.count == 2, "no id left: the spawn is suppressed")
        #expect(simulator.drainEvents() == [.headIDsExhausted(step: 2)])
        #expect(simulator.headCapEpisodeCount == 1, "counts as a cap episode for the controller's pause")
        simulator.step(5)
        #expect(simulator.drainEvents().isEmpty, "announced once")
        #expect(simulator.heads.count == 2 && !simulator.isDead)
        // Undo past the last successful spawn re-arms the announcement.
        simulator.stepBack(7)
        #expect(simulator.nextHeadID == UInt32.max - 1)
        simulator.step(2)
        #expect(simulator.drainEvents() == [.headIDsExhausted(step: 2)])
    }

    // MARK: Measures (F285)

    /// F285: a single occupied box at every scale has no slope — nil, as
    /// the contract says, not "−0.000".
    @Test func boxDimensionIsNilForADegenerateTrack() throws {
        let simulator = try Simulator(rule: ruleString("RL"))
        #expect(simulator.boxCountingDimension() == nil)
        simulator.step(1_000)
        #expect(simulator.boxCountingDimension() != nil)
    }

    // MARK: Simulator validation (F089)

    /// F089: the four `SimulatorError` throws that turn a hand-edited
    /// document into an alert, and `editCells`' validate-before-write.
    @Test func simulatorInitValidatesItsInput() throws {
        let rule = ruleString("RL")
        #expect(throws: SimulatorError.invalidTopology) {
            try Simulator(rule: rule, topology: .torus(width: 0, height: 4))
        }
        #expect(throws: SimulatorError.headCapTooSmall(0)) {
            try Simulator(rule: rule, headCap: 0)
        }
        #expect(throws: SimulatorError.cellSymbolOutOfRange(cell(2, 2))) {
            try Simulator(rule: rule, cells: [cell(2, 2): 2])
        }
        let badHead = Head(id: 0, position: cell(0, 0), direction: .north, state: 3)
        #expect(throws: SimulatorError.headStateOutOfRange(badHead)) {
            try Simulator(rule: rule, heads: [badHead])
        }
        let two = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(1, 0), direction: .north, state: 1),
        ]
        #expect(throws: SimulatorError.tooManyInitialHeads(count: 2, cap: 1)) {
            try Simulator(rule: rule, heads: two, headCap: 1)
        }
        let simulator = try Simulator(rule: rule)
        #expect(throws: SimulatorError.cellSymbolOutOfRange(cell(5, 5))) {
            try simulator.editCells([(cell: cell(1, 1), symbol: 1), (cell: cell(5, 5), symbol: 7)])
        }
        #expect(simulator.symbol(at: cell(1, 1)) == 0, "nothing is written before the batch validates")
    }

    // MARK: Multi-head semantics (F094)

    /// F094's companion pin: an undefined entry halts BEFORE writes, like
    /// `H` — no write, no vote — on every implementation.
    @Test func undefinedBeforeWrite() throws {
        let rule = try RuleTableCodec.parse("-- -- / Rb2 Rb2")
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(0, 0), direction: .north, state: 2),
        ]
        for var sim in TestImplementations.all(rule: rule, heads: heads) {
            sim.step(1)
            #expect(sim.symbol(at: cell(0, 0)) == 1, "surviving head's write lands")
            #expect(sim.liveHeads.map(\.id) == [1])
            #expect(sim.currentStats.haltedHeadCount == 1)
        }
        let engine = try Simulator(rule: rule, heads: heads)
        engine.step(1)
        #expect(engine.drainEvents() == [.headHalted(id: 0, step: 1, cause: .undefinedEntry)])
    }
}
