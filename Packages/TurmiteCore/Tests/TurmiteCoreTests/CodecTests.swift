import Foundation
import Testing
import TurmiteCore

/// SPEC.md §11.6 — codec round-trips and form handling.
@Suite struct CodecTests {
    // MARK: Table form

    @Test func langtonTableRoundTrip() throws {
        let rule = try RuleTableCodec.parse("Rb1 La1")
        #expect(rule.stateCount == 1)
        #expect(rule.symbolCount == 2)
        #expect(RuleTableCodec.format(rule) == "Rb1 La1")
        #expect(rule.form == .ruleString("RL"))
    }

    @Test func turkSpiralTableRoundTrip() throws {
        // Dewdney 1989 p. 181 / Turk 2025 Figure 6.
        let rule = try RuleTableCodec.parse("Lb1 Fa2 / Rb1 Rb1")
        #expect(rule.stateCount == 2)
        #expect(rule.symbolCount == 2)
        #expect(RuleTableCodec.format(rule) == "Lb1 Fa2 / Rb1 Rb1")
        #expect(rule.form == .turmite)
    }

    @Test func haltUndefinedAndSpawnRoundTrip() throws {
        let text = "Rb1[L2] H / -- Fa2"
        let rule = try RuleTableCodec.parse(text)
        #expect(rule.entry(state: 1, symbol: 0).spawn == SpawnSpec(turn: .left, state: 2))
        #expect(rule.entry(state: 1, symbol: 1) == .halt)
        #expect(rule.entry(state: 2, symbol: 0) == .undefined)
        #expect(RuleTableCodec.format(rule) == text)
    }

    @Test func whitespaceAndNewlineRows() throws {
        // Whitespace-insensitive between entries; newline separates rows like '/'.
        let a = try RuleTableCodec.parse("  Rb1\t La1  ")
        #expect(a.stateCount == 1 && a.symbolCount == 2)
        let b = try RuleTableCodec.parse("Lb1 Fa2\nRb1 Rb1")
        #expect(b == (try RuleTableCodec.parse("Lb1 Fa2 / Rb1 Rb1")))
        let c = try RuleTableCodec.parse("Ra2 / La1")
        #expect(c.stateCount == 2 && c.symbolCount == 1)
    }

    @Test func spawnWithSpacesAndLowercase() throws {
        let rule = try RuleTableCodec.parse("rb1[ l 2 ] ra2 / la1 h")
        #expect(RuleTableCodec.format(rule) == "Rb1[L2] Ra2 / La1 H")
    }

    @Test func hexPairSymbols() throws {
        // Q10: '#' + exactly two hex digits, canonical beyond 52 letters.
        #expect(RuleTableCodec.symbolText(0) == "a")
        #expect(RuleTableCodec.symbolText(25) == "z")
        #expect(RuleTableCodec.symbolText(26) == "A")
        #expect(RuleTableCodec.symbolText(51) == "Z")
        #expect(RuleTableCodec.symbolText(52) == "#34")
        #expect(RuleTableCodec.symbolText(255) == "#ff")
        // A 1-state table whose 53 entries write symbol 52 ('#34') in a cycle.
        let entries = (0..<53).map { i in "R\(RuleTableCodec.symbolText(UInt8((i + 1) % 53)))1" }
        let text = entries.joined(separator: " ")
        let rule = try RuleTableCodec.parse(text)
        #expect(rule.symbolCount == 53)
        #expect(RuleTableCodec.format(rule) == text)
        #expect(rule.form == .ruleString(String(repeating: "R", count: 53)))
    }

    @Test func tableErrorsCarryPositionAndReason() {
        #expect(throws: RuleParseError.self) { try RuleTableCodec.parse("Xb1") }
        do {
            _ = try RuleTableCodec.parse("Rb1 Lc1")
            Issue.record("expected out-of-range write symbol to throw")
        } catch let error as RuleParseError {
            #expect(error.offset == 4)
            #expect(error.reason.contains("write symbol"))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
        do {
            _ = try RuleTableCodec.parse("Rb1 La1 / Rb1")
            Issue.record("expected row-length mismatch to throw")
        } catch let error as RuleParseError {
            #expect(error.reason.contains("entries"))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
        // Q5: H is a complete entry — no spawn suffix.
        #expect(throws: RuleParseError.self) { try RuleTableCodec.parse("H[L2] Rb1") }
    }

    // MARK: Rule strings

    @Test func ruleStringRoundTrips() throws {
        for text in ["RL", "RRLL", "RF", "RRLRR", "LLRRLL", "(B)RL", "(FF)RL", "R"] {
            let rule = try RuleStringCodec.parse(text)
            #expect(RuleStringCodec.format(rule) == text, "round-trip of \(text)")
            #expect(rule.form == .ruleString(text))
        }
        // Canonicalisation: case and whitespace.
        #expect(RuleStringCodec.format(try RuleStringCodec.parse("rl")) == "RL")
        #expect(RuleStringCodec.format(try RuleStringCodec.parse("( b ) r l")) == "(B)RL")
    }

    @Test func transientPrefixSemantics() throws {
        // §2.3: "(B)RL has 3 symbols: a → (B, write b) once; then b ↔ c cycling R/L."
        let rule = try RuleStringCodec.parse("(B)RL")
        #expect(rule.symbolCount == 3)
        #expect(rule.entry(state: 1, symbol: 0) == .turn(.back, write: 1, next: 1))
        #expect(rule.entry(state: 1, symbol: 1) == .turn(.right, write: 2, next: 1))
        #expect(rule.entry(state: 1, symbol: 2) == .turn(.left, write: 1, next: 1))
    }

    @Test func ruleStringErrors() {
        for bad in ["", "RXL", "(RL", "()RL", "(RL)", "R)L"] {
            #expect(throws: RuleParseError.self, "input: \(bad)") {
                try RuleStringCodec.parse(bad)
            }
        }
    }

    // MARK: Ant numbers

    @Test func antNumbersBothDirections() throws {
        // Propp/Gale: ant 2 = RL, ant 12 = RRLL (bit 1 = R); mirror pairs
        // share the number.
        let rl = try RuleStringCodec.parse("RL")
        let of = try #require(AntNumber.of(rl))
        #expect(of.decimal == 2 && of.binary == "10" && of.isMirrorTwin == false)

        let lr = try RuleStringCodec.parse("LR")
        let ofMirror = try #require(AntNumber.of(lr))
        #expect(ofMirror.decimal == 2 && ofMirror.binary == "10" && ofMirror.isMirrorTwin == true)

        let rrll = try RuleStringCodec.parse("RRLL")
        #expect(AntNumber.of(rrll)?.decimal == 12)

        #expect(try AntNumber.rule(decimal: 12).form == .ruleString("RRLL"))
        #expect(try AntNumber.rule(binary: "1100").form == .ruleString("RRLL"))
        #expect(try AntNumber.rule(decimal: 1).form == .ruleString("R"))

        // Not numbered: contains F, or a transient prefix, or multi-state.
        #expect(AntNumber.of(try RuleStringCodec.parse("RF")) == nil)
        #expect(AntNumber.of(try RuleStringCodec.parse("(B)RL")) == nil)
        #expect(AntNumber.of(try RuleTableCodec.parse("Lb1 Fa2 / Rb1 Rb1")) == nil)

        #expect(throws: RuleParseError.self) { try AntNumber.rule(decimal: 0) }
        #expect(throws: RuleParseError.self) { try AntNumber.rule(binary: "0110") }
    }

    // MARK: Paste detection

    @Test func pasteDetection() throws {
        #expect(try RuleText.detect("Rb1 La1").form == .table)
        #expect(try RuleText.detect("RL").form == .ruleString)
        #expect(try RuleText.detect("(B)RL").form == .ruleString)
        #expect(try RuleText.detect("ant 12").form == .antDecimal(12))
        #expect(try RuleText.detect("Ant 12").form == .antDecimal(12))
        #expect(try RuleText.detect("12").form == .antDecimal(12))

        // Q9: bare 0/1 digits read as Stewart binary with a decimal alternate.
        let binary = try RuleText.detect("1100")
        #expect(binary.form == .antBinary("1100"))
        #expect(binary.rule.form == .ruleString("RRLL"))
        #expect(binary.alternates.count == 1)
        #expect(binary.alternates[0].1 == .antDecimal(1100))

        // F274: Q9's "leading 1" qualifier — a 0-leading digit string is
        // not a canonical Stewart numeral, so it reads as Propp decimal.
        let zeroLed = try RuleText.detect("0101")
        #expect(zeroLed.form == .antDecimal(101))
        #expect(zeroLed.rule.form == .ruleString("RRLLRLR"))
        #expect(zeroLed.alternates.isEmpty)
        #expect(try RuleText.detect("0100").form == .antDecimal(100))
        #expect(try RuleText.detect("01").form == .antDecimal(1))
        #expect(throws: RuleParseError.self) { try RuleText.detect("00") }

        #expect(throws: RuleParseError.self) { try RuleText.detect("not a rule") }
        #expect(throws: RuleParseError.self) { try RuleText.detect("") }
    }

    /// Lossless promotion (§2.4, §6.1): representing a rule string as table
    /// text and reparsing preserves the machine exactly.
    @Test func losslessPromotionThroughTableText() throws {
        for text in ["RL", "RRLL", "RF", "(B)RL", "R", "RRLRR"] {
            let rule = try RuleStringCodec.parse(text)
            let promoted = try RuleTableCodec.parse(RuleTableCodec.format(rule))
            #expect(promoted == rule, "table-text round trip of \(text)")
            #expect(promoted.form == .ruleString(text))
        }
    }

    // MARK: Patterns

    @Test func patternRoundTrip() throws {
        let pattern = Pattern(
            cells: [
                cell(0, 0): 1, cell(2, 0): 2, cell(-1, -2): 1, cell(0, 3): 3,
            ],
            heads: [
                Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
                Head(id: 1, position: cell(2, -1), direction: .west, state: 3),
            ])
        let text = try PatternCodec.format(pattern)
        let parsed = try PatternCodec.parse(text)
        #expect(parsed == pattern)
    }

    @Test func patternCoordinateConvention() throws {
        // anchor is the first char of the first row; rows read downward while
        // +y is North.
        let text = """
            turmite-pattern v1
            anchor -1 1
            head 0 0 E 2

            b.c
            .d.
            """
        let pattern = try PatternCodec.parse(text)
        #expect(pattern.cells[cell(-1, 1)] == 1)  // 'b' top-left
        #expect(pattern.cells[cell(1, 1)] == 2)  // 'c' top-right
        #expect(pattern.cells[cell(0, 0)] == 3)  // 'd' centre of row below
        #expect(pattern.cells.count == 3)
        #expect(pattern.heads == [Head(id: 0, position: cell(0, 0), direction: .east, state: 2)])
    }

    /// F043: a pattern anchor near the Int32 edge is a parse error, not a trap.
    @Test func patternCoordinatesNearTheGridEdge() throws {
        let fits = try PatternCodec.parse("turmite-pattern v1\nanchor 2147483646 0\n\nbb\n")
        #expect(fits.cells == [CellCoord(x: 2147483646, y: 0): 1, CellCoord(x: 2147483647, y: 0): 1])
        #expect(throws: RuleParseError.self) {
            try PatternCodec.parse("turmite-pattern v1\nanchor 0 -2147483648\n\n.\nb\n")
        }
        do {
            _ = try PatternCodec.parse("turmite-pattern v1\nanchor 2147483647 0\n\nbb\n")
            Issue.record("expected a parse error")
        } catch let error as RuleParseError {
            #expect(error.offset == 41, "the second column of the grid row")
            #expect(error.reason.contains("grid"))
        }
    }

    /// F046/F047: Windows line endings ("\r\n" is ONE Character to Swift)
    /// split rows and lines like LF does, and error offsets still index the
    /// user's own text.
    @Test func crlfLineEndingsParseLikeLF() throws {
        let lf = try RuleTableCodec.parse("Rb1 La1\nLb2 Ra2")
        #expect(try RuleTableCodec.parse("Rb1 La1\r\nLb2 Ra2") == lf)
        #expect(try RuleTableCodec.parse("Rb1 La1\rLb2 Ra2") == lf)
        let pattern = "turmite-pattern v1\nanchor 0 0\nhead 0 0 E 2\n\nb.c\n.d.\n"
        let crlf = pattern.replacingOccurrences(of: "\n", with: "\r\n")
        let a = try PatternCodec.parse(pattern)
        let b = try PatternCodec.parse(crlf)
        #expect(a.cells == b.cells && a.heads == b.heads)
        do {
            _ = try PatternCodec.parse("turmite-pattern v1\r\nanchor 0 0\r\n\r\nb.?\r\n")
            Issue.record("expected an error")
        } catch let error as RuleParseError {
            #expect(error.offset == 33)
        }
    }

    /// F042: characters whose uppercase form is two grapheme clusters (ß,
    /// the ﬁ ligature) are parse errors in every form, never a trap; the
    /// lowercase action letters stay accepted.
    @Test func caseFoldingCharactersAreParseErrors() throws {
        for text in ["ß", "ßb1 La1", "Rb1 \u{FB01}", "\u{FB01}"] {
            #expect(throws: RuleParseError.self) { try RuleTableCodec.parse(text) }
            #expect(throws: (any Error).self) { try RuleText.detect(text) }
        }
        #expect(throws: RuleParseError.self) { try RuleStringCodec.parse("Rß") }
        #expect(try RuleStringCodec.parse("rl") == ruleString("RL"))
        #expect(try RuleTableCodec.parse("rb1 la1") == RuleTableCodec.parse("Rb1 La1"))
    }

    /// F266/F286: the topology validator fails closed on absurd sizes
    /// instead of overflowing inside its own bound check.
    @Test func topologyValidationNeverTraps() throws {
        #expect(!Topology.torus(width: .max, height: 2).isValid)
        #expect(!Topology.torus(width: .min, height: 2).isValid)
        #expect(!Topology.torus(width: 1 << 40, height: 1 << 40).isValid)
        #expect(Topology.torus(width: 1 << 28, height: 1).isValid)
        #expect(Topology.torus(width: 1 << 14, height: 1 << 14).isValid)
        #expect(!Topology.torus(width: (1 << 14) + 1, height: 1 << 14).isValid)
        #expect(throws: SimulatorError.invalidTopology) {
            try Simulator(rule: ruleString("RL"), topology: .torus(width: .max, height: 2))
        }
        let crafted = ExperimentDocument(
            name: "x", rule: "RL", initial: .blank, topology: .torus(width: .max, height: 2),
            palette: "Paper", notes: "", createdAt: Date(timeIntervalSince1970: 0))
        let decoded = try ExperimentDocument.decode(from: try crafted.encoded())
        #expect(!decoded.topology.isValid)
    }

    /// F275: an initial head population is capped like a random region.
    @Test func initialHeadPopulationsAreCapped() throws {
        let flood = InitialCondition(components: [
            .randomHeads(
                RandomHeads(
                    rect: CellRect(minX: 0, minY: 0, maxX: 4095, maxY: 4095), density: 1,
                    stateWeights: [1], seed: 1))
        ])
        do {
            _ = try flood.resolve(symbolCount: 2)
            Issue.record("expected the default cap to refuse 16.7M heads")
        } catch InitialConditionError.tooManyHeads(_, let limit) {
            #expect(limit == 1 << 20)
        }
        let crowd = InitialCondition(components: [
            .randomHeads(
                RandomHeads(
                    rect: CellRect(minX: 0, minY: 0, maxX: 199, maxY: 99), density: 1,
                    stateWeights: [1], seed: 1))
        ])
        #expect(throws: InitialConditionError.self) { try crowd.resolve(symbolCount: 2, headLimit: 100) }
        #expect(try crowd.resolve(symbolCount: 2).heads.count == 20_000)
        // Explicit heads count too, and the engine refuses above its cap.
        let fifty = (0..<50).map {
            Head(id: UInt32($0), position: CellCoord(x: Int32($0), y: 0), direction: .north, state: 1)
        }
        #expect(throws: InitialConditionError.self) {
            try InitialCondition(heads: fifty).resolve(symbolCount: 2, headLimit: 49)
        }
        #expect(throws: SimulatorError.tooManyInitialHeads(count: 50, cap: 4)) {
            try Simulator(rule: ruleString("RL"), heads: fifty, headCap: 4)
        }
    }

    @Test func patternErrors() {
        #expect(throws: RuleParseError.self) { try PatternCodec.parse("no magic\n\nb") }
        #expect(throws: RuleParseError.self) {
            try PatternCodec.parse("turmite-pattern v1\nanchor x y\n\nb")
        }
        #expect(throws: RuleParseError.self) {
            try PatternCodec.parse("turmite-pattern v1\nhead 0 0 Q 1\n\nb")
        }
        #expect(throws: RuleParseError.self) {
            try PatternCodec.parse("turmite-pattern v1\n\n?!")
        }
    }

    // MARK: Experiment documents

    @Test func experimentDocumentRoundTrip() throws {
        let document = ExperimentDocument(
            name: "Langton's vant",
            rule: "RL",
            initial: InitialCondition(
                components: [
                    .cells([PlacedCell(x: 3, y: -2, symbol: 1)]),
                    .randomRegion(
                        RandomRegion(
                            rect: CellRect(minX: -4, minY: -4, maxX: 4, maxY: 4),
                            weights: [0.8, 0.2], seed: 42)),
                ],
                heads: [Head(id: 0, position: cell(0, 0), direction: .east, state: 1)]),
            topology: .torus(width: 64, height: 64),
            notes: "test document",
            createdAt: Date(timeIntervalSince1970: 1_755_000_000))
        let data = try document.encoded()
        let decoded = try ExperimentDocument.decode(from: data)
        #expect(decoded == document)
        #expect(try decoded.machineRule().form == .ruleString("RL"))
    }

    @Test func experimentVersionGate() throws {
        var document = ExperimentDocument(name: "x", rule: "RL", createdAt: .distantPast)
        document.formatVersion = 99
        let data = try document.encoded()
        #expect(throws: ExperimentDocumentError.unsupportedFormatVersion(99)) {
            try ExperimentDocument.decode(from: data)
        }
    }

    @Test func initialConditionResolution() throws {
        // Layering: random region first, drawn cells overwrite, blank erases.
        let condition = InitialCondition(
            components: [
                .randomRegion(
                    RandomRegion(
                        rect: CellRect(minX: 0, minY: 0, maxX: 7, maxY: 7),
                        weights: [0, 1], seed: 7)),  // all cells symbol 1
                .cells([
                    PlacedCell(x: 0, y: 0, symbol: 0),  // erase one
                    PlacedCell(x: 1, y: 1, symbol: 2),  // overwrite one
                ]),
            ])
        let resolved = try condition.resolve(symbolCount: 3)
        #expect(resolved.cells.count == 63)  // 64 − erased + overwritten stays
        #expect(resolved.cells[cell(0, 0)] == nil)
        #expect(resolved.cells[cell(1, 1)] == 2)
        #expect(resolved.heads == [.initial])  // default head when none given

        // Determinism: identical value → identical resolution.
        let again = try condition.resolve(symbolCount: 3)
        #expect(again.cells == resolved.cells)

        // Out-of-range symbols refused.
        #expect(throws: InitialConditionError.self) {
            _ = try InitialCondition(components: [.cells([PlacedCell(x: 0, y: 0, symbol: 9)])])
                .resolve(symbolCount: 2)
        }
    }

    /// §7.8 never-crash: an absurd random-region rect is refused instead of
    /// hanging the resolver for 10¹⁰ iterations.
    @Test func giganticRandomRegionIsRefused() {
        let condition = InitialCondition(components: [
            .randomRegion(
                RandomRegion(
                    rect: CellRect(minX: -100_000, minY: -100_000, maxX: 100_000, maxY: 100_000),
                    weights: [0.5, 0.5], seed: 1))
        ])
        #expect(throws: InitialConditionError.self) {
            _ = try condition.resolve(symbolCount: 2)
        }
    }

    /// Parse-error offsets refer to the original text even with leading
    /// whitespace (detect trims before parsing).
    @Test func detectionErrorOffsetsSurviveLeadingWhitespace() {
        do {
            _ = try RuleText.detect("   RXL")
            Issue.record("expected a parse error")
        } catch let error as RuleParseError {
            // Table reading gets furthest: action R, symbol X, then a state
            // digit expected where the L sits — raw offset 5 (3 spaces + 2).
            #expect(error.offset == 5, "offset counts the leading whitespace")
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }
}

extension CodecTests {
    /// §7 Exports: the live world's pattern text round-trips through the
    /// §4.6 codec — cells and heads — and the size cap throws, not hangs.
    @Test func liveWorldPatternExportRoundTrips() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.step(500)
        let text = try sim.patternText()
        let pattern = try PatternCodec.parse(text)
        // Independent expectation: scan the known bounding box publicly.
        var expected: [CellCoord: UInt8] = [:]
        let box = try #require(sim.stats.trackBoundingBox)
        for y in box.minY...box.maxY {
            for x in box.minX...box.maxX {
                let symbol = sim.symbol(at: CellCoord(x: x, y: y))
                if symbol != 0 { expected[CellCoord(x: x, y: y)] = symbol }
            }
        }
        #expect(pattern.cells == expected)
        #expect(pattern.heads.map(\.position) == sim.heads.map(\.position))
        #expect(pattern.heads.map(\.direction) == sim.heads.map(\.direction))
        #expect(pattern.heads.map(\.state) == sim.heads.map(\.state))

        // The cap throws a typed error instead of walking a huge box.
        try sim.editCells([(cell: CellCoord(x: 1 << 14, y: 1 << 14), symbol: 1)])
        #expect(throws: PatternExportError.self) {
            _ = try sim.patternText(maxCells: 1 << 20)
        }
    }

    /// The export's risk areas the RL case cannot reach: an empty world, a
    /// torus (wrapped coordinates), several heads, and a head outside the
    /// cell bounding box (adversarial review, M7).
    @Test func patternExportEdgeCases() throws {
        // Empty world: heads only, no cells.
        let empty = try Simulator(rule: ruleString("RL"))
        let emptyPattern = try PatternCodec.parse(try empty.patternText())
        #expect(emptyPattern.cells.isEmpty)
        #expect(emptyPattern.heads.map(\.position) == [cell(0, 0)])

        // Torus, two heads, 500 steps: cells and heads land in [0, 16)².
        let torus = try Simulator(
            rule: ruleString("RL"),
            heads: [
                Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
                Head(id: 1, position: cell(7, 3), direction: .south, state: 1),
            ],
            topology: .torus(width: 16, height: 16))
        torus.step(500)
        let torusPattern = try PatternCodec.parse(try torus.patternText())
        var expected: [CellCoord: UInt8] = [:]
        for y in Int32(0)..<16 {
            for x in Int32(0)..<16 {
                let symbol = torus.symbol(at: cell(x, y))
                if symbol != 0 { expected[cell(x, y)] = symbol }
            }
        }
        #expect(torusPattern.cells == expected)
        #expect(torusPattern.heads.map(\.position) == torus.heads.map(\.position))
        #expect(torusPattern.heads.map(\.state) == torus.heads.map(\.state))
        #expect(torusPattern.heads.allSatisfy { (0..<16).contains($0.position.x) && (0..<16).contains($0.position.y) })

        // A head far outside the cell bounding box survives the round trip
        // (the cap measures cells only; heads ride along).
        let wanderer = try Simulator(
            rule: ruleString("RL"),
            cells: [cell(0, 0): 1],
            heads: [Head(id: 0, position: cell(5_000, -5_000), direction: .east, state: 1)])
        let farPattern = try PatternCodec.parse(try wanderer.patternText(maxCells: 16))
        #expect(farPattern.cells == [cell(0, 0): 1])
        #expect(farPattern.heads.map(\.position) == [cell(5_000, -5_000)])
    }


    // MARK: Fix phase Batch 4 — document notes, validation, heads-only resolution

    /// F194/F293: the Log tab's notes travel in the document (format v2).
    @Test func experimentDocumentCarriesLogNotes() throws {
        let document = ExperimentDocument(
            name: "RL", rule: "RL", notes: "doc notes",
            log: [LogNote(step: 11_264, text: "highway starts here"), LogNote(step: 0, text: "start")],
            createdAt: Date(timeIntervalSince1970: 1_755_000_000))
        #expect(document.formatVersion == ExperimentDocument.automaticFormatVersion)
        let decoded = try ExperimentDocument.decode(from: try document.encoded())
        #expect(decoded == document)
        #expect(decoded.log.map(\.step) == [11_264, 0])
    }

    // MARK: Document format v3 (QUESTIONS.md Q29)

    /// The saved position round-trips; a bare document writes `step` and
    /// none of the optional keys.
    @Test func experimentDocumentV3RoundTrip() throws {
        let document = ExperimentDocument(
            name: "Langton's vant", rule: "RL", notes: "n",
            step: 11_200, headCap: 65_536, capAnnounced: true,
            digest: ExperimentDocument.digestString(0x9E37_79B9_7F4A_7C15),
            state: Data([0x01, 0x4B, 0x4D, 0x54, 7, 7, 7]), savedWith: "0.8.0 (8)",
            createdAt: Date(timeIntervalSince1970: 1_755_000_000))
        #expect(document.formatVersion == 3)
        let decoded = try ExperimentDocument.decode(from: try document.encoded())
        #expect(decoded == document)
        #expect(decoded.capAnnounced == true)
        #expect(decoded.digestValue == 0x9E37_79B9_7F4A_7C15)
        #expect(document.digest == "9e3779b97f4a7c15")
        let bare = ExperimentDocument(name: "x", rule: "RL", createdAt: Date(timeIntervalSince1970: 0))
        let object = try JSONSerialization.jsonObject(with: try bare.encoded()) as! [String: Any]
        #expect(object["step"] as? Int == 0)
        #expect(object["headCap"] == nil && object["digest"] == nil && object["capAnnounced"] == nil)
        #expect(object["state"] == nil && object["savedWith"] == nil)
    }

    /// A format-version-2 file decodes at step 0 with no cap, digest or state.
    @Test func experimentDocumentV2DecodesAtStepZero() throws {
        let document = ExperimentDocument(
            name: "x", rule: "RL", notes: "n", log: [LogNote(step: 3, text: "t")],
            step: 99, headCap: 5, digest: "00000000000000ff",
            createdAt: Date(timeIntervalSince1970: 0))
        var object = try JSONSerialization.jsonObject(with: try document.encoded()) as! [String: Any]
        for key in ["step", "headCap", "capAnnounced", "digest", "state", "savedWith"] {
            object.removeValue(forKey: key)
        }
        object["formatVersion"] = 2
        let decoded = try ExperimentDocument.decode(from: try JSONSerialization.data(withJSONObject: object))
        #expect(decoded.formatVersion == 2 && decoded.step == 0 && decoded.headCap == nil)
        #expect(decoded.capAnnounced == nil)
        #expect(decoded.digest == nil && decoded.state == nil && decoded.savedWith == nil)
        #expect(decoded.log.map(\.step) == [3] && decoded.notes == "n")
    }

    /// Crafted position fields decode or throw a `DecodingError`; the
    /// head-cap refusal is the app's (it clamps with an alert).
    @Test func experimentDocumentCraftedPositionFieldsNeverTrap() throws {
        let base = ExperimentDocument(name: "x", rule: "RL", createdAt: Date(timeIntervalSince1970: 0))
        let object = try JSONSerialization.jsonObject(with: try base.encoded()) as! [String: Any]
        func decode(_ patch: [String: Any]) throws -> ExperimentDocument {
            var patched = object
            for (key, value) in patch { patched[key] = value }
            return try ExperimentDocument.decode(from: try JSONSerialization.data(withJSONObject: patched))
        }
        #expect(try decode(["step": UInt64.max]).step == UInt64.max)
        #expect(throws: DecodingError.self) { try decode(["step": -1]) }
        #expect(throws: DecodingError.self) { try decode(["step": 1e30]) }
        #expect(try decode(["headCap": 0]).headCap == 0)
        #expect(try decode(["headCap": -5]).headCap == -5)
        #expect(try decode(["capAnnounced": false]).capAnnounced == false)
        #expect(throws: DecodingError.self) { try decode(["capAnnounced": "yes"]) }
        #expect(try decode(["digest": "not hex"]).digestValue == nil)
        #expect(try decode(["digest": "ff"]).digestValue == nil)
        #expect(throws: DecodingError.self) { try decode(["state": "not base64!!"]) }
        #expect(try decode(["state": Data([1, 2, 3]).base64EncodedString()]).state == Data([1, 2, 3]))
    }

    /// A format-version-1 file (no `log` key) still opens, with an empty log.
    @Test func experimentDocumentV1DecodesWithoutLog() throws {
        let document = ExperimentDocument(
            name: "x", rule: "RL", notes: "n", createdAt: Date(timeIntervalSince1970: 0))
        var object = try JSONSerialization.jsonObject(with: try document.encoded()) as! [String: Any]
        object.removeValue(forKey: "log")
        object["formatVersion"] = 1
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try ExperimentDocument.decode(from: data)
        #expect(decoded.formatVersion == 1)
        #expect(decoded.log.isEmpty)
        #expect(decoded.notes == "n" && decoded.rule == "RL")
    }

    private static func failure(_ body: () throws -> Void) -> InitialConditionError? {
        do {
            try body()
            return nil
        } catch {
            return error as? InitialConditionError
        }
    }

    /// F121: `validate` refuses exactly what `resolve` refuses — plus a head
    /// state the rule lacks — without materialising a cell. F186: non-finite
    /// weights are refused at the engine boundary.
    @Test func validationMatchesResolution() throws {
        func region(_ weights: [Double], rect: CellRect = CellRect(minX: -2, minY: -2, maxX: 2, maxY: 2))
            -> InitialCondition
        {
            InitialCondition(components: [.randomRegion(RandomRegion(rect: rect, weights: weights, seed: 1))])
        }
        let badWeights = InitialConditionError.badWeights("weights must be finite and ≥ 0 with a positive sum")
        let pattern = "turmite-pattern v1\nanchor 0 0\nhead 2 1 N 1\n\n.b.\nb.b\n"
        let cases: [(InitialCondition, InitialConditionError?)] = [
            (.blank, nil),
            (InitialCondition(components: [.cells([PlacedCell(x: 1, y: 1, symbol: 1)])]), nil),
            (
                InitialCondition(components: [.cells([PlacedCell(x: 1, y: 1, symbol: 2)])]),
                .symbolOutOfRange(symbol: 2, symbolCount: 2)
            ),
            (region([0.5, 0.5]), nil),
            (region([1, .infinity]), badWeights),
            (region([1, .nan]), badWeights),
            (region([-1, 2]), badWeights),
            (region([0, 0]), badWeights),
            (region([1, 1, 1]), .symbolOutOfRange(symbol: 2, symbolCount: 2)),
            (
                region([1], rect: CellRect(minX: 3, minY: 0, maxX: 2, maxY: 0)),
                .invalidRect(CellRect(minX: 3, minY: 0, maxX: 2, maxY: 0))
            ),
            (
                region([1], rect: CellRect(minX: 0, minY: 0, maxX: 4096, maxY: 4096)),
                .regionTooLarge(cells: 4_097 * 4_097, limit: 1 << 24)
            ),
            (InitialCondition(components: [.pattern(pattern)]), nil),
            (
                InitialCondition(components: [.pattern("turmite-pattern v1\nanchor 0 0\n\n.z.\n")]),
                .symbolOutOfRange(symbol: 25, symbolCount: 2)
            ),
            (
                InitialCondition(components: [
                    .randomHeads(
                        RandomHeads(
                            rect: CellRect(minX: 0, minY: 0, maxX: 3, maxY: 3), density: 2,
                            stateWeights: [1], seed: 1))
                ]),
                .badWeights("head density must lie in 0…1")
            ),
            (
                InitialCondition(components: [
                    .randomHeads(
                        RandomHeads(
                            rect: CellRect(minX: 0, minY: 0, maxX: 3, maxY: 3), density: 0.5,
                            stateWeights: [1, .infinity], seed: 1))
                ]),
                .badWeights("state weights must be finite and ≥ 0 with a positive sum")
            ),
        ]
        for (condition, expected) in cases {
            let resolved = Self.failure { _ = try condition.resolve(symbolCount: 2) }
            let validated = Self.failure { try condition.validate(symbolCount: 2, stateCount: 2) }
            #expect(resolved == expected, "resolve: \(condition)")
            #expect(validated == expected, "validate: \(condition)")
        }
        // A head state beyond the rule's: resolve passes (it checks symbols),
        // validate refuses — the gap the Lab's keep-the-IC check closes.
        let tallState = InitialCondition(
            heads: [Head(id: 0, position: cell(0, 0), direction: .north, state: 3)])
        #expect(Self.failure { _ = try tallState.resolve(symbolCount: 2) } == nil)
        #expect(
            Self.failure { try tallState.validate(symbolCount: 2, stateCount: 2) }
                == .headStateOutOfRange(state: 3, stateCount: 2))
        #expect(Self.failure { try tallState.validate(symbolCount: 2, stateCount: 3) } == nil)
        // The head limit applies through the random population, identically.
        let flood = InitialCondition(components: [
            .randomHeads(
                RandomHeads(
                    rect: CellRect(minX: 0, minY: 0, maxX: 15, maxY: 15), density: 1,
                    stateWeights: [1], seed: 1))
        ])
        #expect(
            Self.failure { _ = try flood.resolve(symbolCount: 2, headLimit: 10) }
                == .tooManyHeads(count: 11, limit: 10))
        #expect(
            Self.failure { try flood.validate(symbolCount: 2, stateCount: 2, headLimit: 10) }
                == .tooManyHeads(count: 11, limit: 10))
    }

    /// F106: the heads-only resolution is the full resolution's head list —
    /// component heads in component order (pattern headers, sampled
    /// populations with continuing ids), then the explicit list, then the
    /// default head — for every mix.
    @Test func headsOnlyResolutionMatchesFullResolution() throws {
        let pattern = "turmite-pattern v1\nanchor 0 0\nhead 2 1 N 1\nhead -1 0 E 2\n\n.b.\nb.b\n"
        let population = RandomHeads(
            rect: CellRect(minX: -8, minY: -8, maxX: 8, maxY: 8), density: 0.3,
            stateWeights: [1, 2], seed: 7)
        let mixes: [InitialCondition] = [
            .blank,
            InitialCondition(heads: [Head(id: 9, position: cell(5, 5), direction: .west, state: 2)]),
            InitialCondition(components: [.pattern(pattern)]),
            InitialCondition(components: [.randomHeads(population)]),
            InitialCondition(
                components: [
                    .pattern(pattern), .randomHeads(population),
                    .cells([PlacedCell(x: 0, y: 0, symbol: 1)]),
                    .randomRegion(
                        RandomRegion(
                            rect: CellRect(minX: -3, minY: -3, maxX: 3, maxY: 3), weights: [1, 1],
                            seed: 3)),
                ],
                heads: [Head(id: 9, position: cell(5, 5), direction: .west, state: 2)]),
        ]
        for mix in mixes {
            let full = try mix.resolve(symbolCount: 2).heads
            let headsOnly = try mix.resolveHeads()
            #expect(headsOnly == full)
            #expect(!headsOnly.isEmpty)
        }
        #expect(try InitialCondition.blank.resolveHeads() == [.initial])
        // The limit is enforced the same way on both paths.
        let heavy = mixes[4]
        #expect(
            Self.failure { _ = try heavy.resolveHeads(headLimit: 3) }
                == Self.failure { _ = try heavy.resolve(symbolCount: 2, headLimit: 3) })
        #expect(Self.failure { _ = try heavy.resolveHeads(headLimit: 3) } != nil)
    }

    /// Post-batch review of Batch 4: a superseded world build must stop
    /// allocating — resolution honours task cancellation between rows.
    @Test func resolutionHonoursTaskCancellation() async {
        let big = InitialCondition(components: [
            .randomRegion(
                RandomRegion(
                    rect: CellRect(minX: -1024, minY: -1024, maxX: 1023, maxY: 1023),
                    weights: [1, 1], seed: 1))
        ])
        let task = Task.detached { () -> Bool in
            do {
                _ = try big.resolve(symbolCount: 2)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        task.cancel()
        #expect(await task.value, "a cancelled resolve throws CancellationError")
        // Uncancelled, the same condition resolves.
        #expect(throws: Never.self) { _ = try big.resolve(symbolCount: 2) }
    }

    /// F045 (fix phase Batch 5): the compact description is the canonical
    /// text, transient prefix included — "(B)RL" is not "BRL".
    @Test func compactDescriptionKeepsTheTransientPrefix() throws {
        #expect(try RuleText.detect("(B)RL").rule.compactDescription == "(B)RL")
        #expect(try RuleText.detect("RL").rule.compactDescription == "RL")
        #expect(try RuleText.detect("RRLL").rule.compactDescription == "RRLL")
        let long = String(repeating: "RL", count: 14)  // 28 letters: past the budget
        #expect(try RuleText.detect(long).rule.compactDescription.hasSuffix("table"))
        #expect(try RuleTableCodec.parse("Rb1 La1 Fc1").compactDescription == "1-state × 3-symbol table")
    }
}
