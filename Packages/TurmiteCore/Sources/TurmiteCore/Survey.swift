import Foundation

// Survey mode — SPEC.md §9.5: the naturalist instrument. Headless budgeted
// runs over a rule space, classified per (rule, initial condition) from the
// §4.5 detectors at budget end, on a cancellable task pool with partial
// results usable immediately.

/// What to survey.
public struct SurveyScope: Hashable, Codable, Sendable {
    public enum Kind: Hashable, Codable, Sendable {
        /// Keep only L-leading strings and record each mirror twin (GPST 1995).
        case exhaustiveLR(minLength: Int, maxLength: Int)
        /// All {L,R,F,B} strings of these lengths, one row per mirror pair
        /// (mirror = swap L↔R; the lexicographically smaller form runs).
        case exhaustiveLRFB(minLength: Int, maxLength: Int)
        /// Seeded random sample under §4.6 constraints.
        case random(count: Int, constraints: RandomRuleConstraints, seed: UInt64)
    }

    public var kind: Kind
    /// Extra seeded random-region starts per rule beyond the blank start
    /// (§9.5: single-run classification is provably insufficient — one rule
    /// can admit many distinct highways).
    public var extraInitialConditions: Int
    public var initialConditionSeed: UInt64

    public init(
        kind: Kind, extraInitialConditions: Int = 0, initialConditionSeed: UInt64 = 1
    ) {
        self.kind = kind
        self.extraInitialConditions = extraInitialConditions
        self.initialConditionSeed = initialConditionSeed
    }
}

/// A structurally impossible or out-of-cap scope (a hand-edited document —
/// enumeration must alert, never trap or hang).
public enum SurveyScopeError: Error, Equatable, Sendable {
    case invalidLengths
    case countOutOfRange
    case tooManyInitialConditions
    /// Random constraints outside what `MachineRule` can build, or a space
    /// with no nontrivial rule (a 1×1 table) — a hand-edited document
    /// (review F054).
    case invalidConstraints
}

extension SurveyScope {
    /// §9.5's caps: {L,R} n ≤ 8; {L,R,F,B} n ≤ 4; bounded random counts.
    /// `SurveyDocument.decode` validates before any enumeration.
    public func validate() throws {
        switch kind {
        case .exhaustiveLR(let minLength, let maxLength):
            guard minLength >= 1, maxLength >= minLength, maxLength <= 8 else {
                throw SurveyScopeError.invalidLengths
            }
        case .exhaustiveLRFB(let minLength, let maxLength):
            guard minLength >= 1, maxLength >= minLength, maxLength <= 4 else {
                throw SurveyScopeError.invalidLengths
            }
        case .random(let count, let constraints, _):
            guard (1...100_000).contains(count) else {
                throw SurveyScopeError.countOutOfRange
            }
            guard constraints.stateRange.lowerBound >= 1, constraints.stateRange.upperBound <= 255,
                constraints.symbolRange.lowerBound >= 1, constraints.symbolRange.upperBound <= 256,
                constraints.lettersOnly
                    ? constraints.symbolRange.upperBound >= 2
                    : constraints.stateRange.upperBound * constraints.symbolRange.upperBound >= 2
            else {
                throw SurveyScopeError.invalidConstraints
            }
        }
        guard (0...64).contains(extraInitialConditions) else {
            throw SurveyScopeError.tooManyInitialConditions
        }
    }
}

/// Per-run budget.
public struct SurveyBudget: Hashable, Codable, Sendable {
    public var maxSteps: UInt64
    /// Wall-clock cap per run — a safety valve for pathological rules
    /// (checked between adaptively sized chunks).
    public var wallClockSeconds: Double
    /// Head cap for survey worlds — far below the Lab's 2²⁰ default: a
    /// spawn-happy random rule at a million heads costs hours per chunk and
    /// classifies nothing (M8 review).
    public var maxHeads: Int

    public init(
        maxSteps: UInt64 = 1_000_000, wallClockSeconds: Double = 10, maxHeads: Int = 1 << 16
    ) {
        self.maxSteps = maxSteps
        self.wallClockSeconds = wallClockSeconds
        self.maxHeads = max(1, maxHeads)
    }

    enum CodingKeys: String, CodingKey {
        case maxSteps, wallClockSeconds, maxHeads
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        maxSteps = try container.decode(UInt64.self, forKey: .maxSteps)
        wallClockSeconds = try container.decode(Double.self, forKey: .wallClockSeconds)
        // Absent in format-v1 documents written before the cap existed.
        maxHeads = try container.decodeIfPresent(Int.self, forKey: .maxHeads) ?? 1 << 16
        guard maxSteps > 0, wallClockSeconds.isFinite, wallClockSeconds > 0,
            (1...(1 << 24)).contains(maxHeads) else { throw SurveyDocumentError.invalidBudget }
    }
}

/// §9.5's classification, decided at budget end. "Detected", never
/// "proved" — the §4.5 wording rule applies to every case.
public enum SurveyClassification: Hashable, Codable, Sendable {
    case halted(step: UInt64)
    case boundedCycle(period: Int)
    case highway(period: Int, driftX: Int32, driftY: Int32, onset: UInt64)
    /// Symmetry episodes recur through the run (≥ 8 events, the latest
    /// within the final 15/16 of the steps actually run — measured against
    /// the catalogue: RRLL-family rules log 138–1,865 episodes with the
    /// last ≥ 11% of budget, while transient-then-chaos rules log ≤ 5,
    /// all before step 700).
    case recurrentSymmetry(kind: SymmetryKind, events: Int, lastStep: UInt64)
    case unresolved

    public var label: String {
        switch self {
        case .halted(let step): "halted (\(step.formatted()))"
        case .boundedCycle(let period): "bounded cycle (\(period.formatted()))"
        case .highway(let period, let dx, let dy, _):
            "highway (\(period.formatted()), drift (\(dx), \(dy)))"
        case .recurrentSymmetry(let kind, let events, _):
            "recurrent symmetry (\(kind.displayName), \(events.formatted()) events)"
        case .unresolved: "unresolved"
        }
    }
}

/// One survey result row.
public struct SurveyRow: Hashable, Codable, Sendable, Identifiable {
    public var ruleText: String
    /// Ant number (decimal) for plain {L,R} strings.
    public var antNumber: Int?
    /// The mirror twin this row also stands for (L↔R swapped), if distinct.
    public var mirrorTwin: String?
    /// §2.6 repetition reduction: the primitive string this rule replays
    /// (colours mod primitive length), e.g. ant 10 → RL.
    public var reducesTo: String?
    /// 0 = the blank §2.5 start; 1… = seeded random-region starts.
    public var initialConditionIndex: Int
    public var classification: SurveyClassification
    public var stepsRun: UInt64
    public var trackCells: Int
    /// Least-squares slope of log bbox-area against log step over the
    /// growth series tail (≈ 1 plane-filling, ≈ 0 bounded).
    public var growthExponent: Double?
    public var cellEntropy: Double?
    public var boxDimension: Double?
    /// Where the Lab should land when the row is opened.
    public var interestingStep: UInt64

    public var id: String { "\(ruleText)#\(initialConditionIndex)" }
}

public enum SurveyDocumentError: Error, Equatable, Sendable {
    /// Written by a later release (review F061: a future document decoded
    /// with whatever fields happened to match, or failed with a generic
    /// decoding error).
    case unsupportedFormatVersion(Int)
    case invalidBudget, invalidRowCount, invalidRow(Int)
}

/// A saved survey — scope, budget and rows; reproducible (seeds included).
public struct SurveyDocument: Codable, Sendable {
    public static let currentFormatVersion = 1
    public var formatVersion: Int
    public var scope: SurveyScope
    public var budget: SurveyBudget
    public var rows: [SurveyRow]
    public var createdAt: Date
    /// How many rows the scope has in total: a document saved while a run
    /// was still in progress (§9.5: partial results usable immediately)
    /// holds fewer, and says so (review F217). Absent in older documents,
    /// which were only ever written complete.
    public var expectedRows: Int?

    public var isPartial: Bool { expectedRows.map { rows.count < $0 } ?? false }

    public init(
        scope: SurveyScope, budget: SurveyBudget, rows: [SurveyRow], createdAt: Date,
        expectedRows: Int? = nil
    ) {
        self.formatVersion = Self.currentFormatVersion
        self.scope = scope
        self.budget = budget
        self.rows = rows
        self.createdAt = createdAt
        self.expectedRows = expectedRows
    }

    enum CodingKeys: String, CodingKey {
        case formatVersion, scope, budget, rows, createdAt, expectedRows
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        scope = try container.decode(SurveyScope.self, forKey: .scope)
        budget = try container.decode(SurveyBudget.self, forKey: .budget)
        rows = try container.decode([SurveyRow].self, forKey: .rows)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        expectedRows = try container.decodeIfPresent(Int.self, forKey: .expectedRows)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> SurveyDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(SurveyDocument.self, from: data)
        guard document.formatVersion <= currentFormatVersion else {
            throw SurveyDocumentError.unsupportedFormatVersion(document.formatVersion)
        }
        try document.scope.validate()
        let scope = document.scope
        let ruleCount: Int
        switch scope.kind {
        case .random(let count, _, _): ruleCount = count
        default:
            var base = scope
            base.extraInitialConditions = 0
            ruleCount = SurveyRunner.items(for: base).count
        }
        let expected = document.expectedRows ?? document.rows.count
        guard document.formatVersion >= 1, expected >= document.rows.count,
            expected <= ruleCount * (scope.extraInitialConditions + 1),
            document.expectedRows == nil || expected.isMultiple(of: scope.extraInitialConditions + 1)
        else { throw SurveyDocumentError.invalidRowCount }
        var ids = Set<String>()
        var rules = Set<String>()
        for (index, row) in document.rows.enumerated() {
            guard (0...scope.extraInitialConditions).contains(row.initialConditionIndex),
                ids.insert(row.id).inserted, row.stepsRun <= document.budget.maxSteps,
                row.trackCells >= 0, row.interestingStep <= row.stepsRun,
                !rules.insert(row.ruleText).inserted || (try? RuleText.detect(row.ruleText)) != nil,
                rules.count <= ruleCount
            else { throw SurveyDocumentError.invalidRow(index + 1) }
        }
        return document
    }
}

public enum SurveyRunner {
    /// One work item: a rule text plus an initial condition.
    public struct Item: Hashable, Sendable {
        public let ruleText: String
        public let mirrorTwin: String?
        public let initialConditionIndex: Int
        public let initialCondition: InitialCondition
    }

    // MARK: Enumeration

    /// Mirror of a rule string: L↔R swapped (F/B/other letters unchanged).
    static func mirrorText(_ text: String) -> String {
        String(
            text.map { character in
                character == "L" ? "R" : character == "R" ? "L" : character
            })
    }

    /// The work list for a scope (rules × initial conditions), in a stable
    /// deterministic order.
    /// Random constraints brought inside `MachineRule`'s own limits (states
    /// 1…255, symbols 1…256 — 2…256 for rule strings), preserving
    /// `lower <= upper`.
    static func clamped(_ c: RandomRuleConstraints) -> RandomRuleConstraints {
        func clamp(_ range: ClosedRange<Int>, to bounds: ClosedRange<Int>) -> ClosedRange<Int> {
            let lower = min(max(range.lowerBound, bounds.lowerBound), bounds.upperBound)
            let upper = min(max(range.upperBound, lower), bounds.upperBound)
            return lower...upper
        }
        var clamped = c
        clamped.stateRange = clamp(c.stateRange, to: 1...255)
        clamped.symbolRange = clamp(c.symbolRange, to: (c.lettersOnly ? 2 : 1)...256)
        return clamped
    }

    public static func items(for scope: SurveyScope) -> [Item] {
        var ruleTexts: [(text: String, mirror: String?)] = []
        switch scope.kind {
        case .exhaustiveLR(let rawMin, let rawMax):
            // Defensive clamps mirror validate() so even an unvalidated
            // scope cannot trap (inverted range) or hang (huge lengths).
            let maxLength = min(max(1, rawMax), 8)
            let minLength = min(max(1, rawMin), maxLength)
            for length in minLength...maxLength {
                // L-first canonical form: fix the leading L, enumerate the rest.
                for value in 0..<(1 << (length - 1)) {
                    var text = "L"
                    for bit in stride(from: length - 2, through: 0, by: -1) {
                        text += (value >> bit) & 1 == 1 ? "R" : "L"
                    }
                    ruleTexts.append((text, mirrorText(text)))
                }
            }
        case .exhaustiveLRFB(let rawMin, let rawMax):
            let letters: [Character] = ["L", "R", "F", "B"]
            let maxLength = min(max(1, rawMax), 4)
            let minLength = min(max(1, rawMin), maxLength)
            for length in minLength...maxLength {
                var count = 1
                for _ in 0..<length { count *= 4 }
                for value in 0..<count {
                    var text = ""
                    var v = value
                    for _ in 0..<length {
                        text.append(letters[v & 3])
                        v >>= 2
                    }
                    let mirror = mirrorText(text)
                    // One row per mirror pair: the lexicographically smaller
                    // member runs (a self-mirror string has no twin).
                    if text < mirror {
                        ruleTexts.append((text, mirror))
                    } else if text == mirror {
                        ruleTexts.append((text, nil))
                    }
                }
            }
        case .random(let count, let rawConstraints, let seed):
            // Sampled without replacement: duplicates would collide row ids
            // and burn budget re-running identical items (M8 review). Small
            // spaces simply yield fewer rules than asked. Constraints are
            // clamped like the lengths above, so even an unvalidated scope
            // cannot trap (F054).
            let constraints = Self.clamped(rawConstraints)
            var rng = SplitMix64(seed: seed)
            var seen = Set<String>()
            let target = min(max(0, count), 100_000)
            var attempts = 0
            // Saturation-aware (review F060): a request larger than its
            // space used to run the whole 64×count attempt budget (6.4M
            // draws, seconds on the main actor). Once a run of draws finds
            // nothing new that is long against what has been found, the
            // space is exhausted. The rules discovered, and their order,
            // are unchanged for every seed.
            var sinceNew = 0
            while seen.count < target, attempts < target * 64 + 256 {
                if Task.isCancelled { return [] }
                attempts += 1
                guard let rule = MachineRule.random(constraints: constraints, using: &rng) else {
                    sinceNew += 1
                    if sinceNew > 16 * seen.count + 64 { break }
                    continue
                }
                let text = RuleText.format(rule)
                if seen.insert(text).inserted {
                    ruleTexts.append((text, nil))
                    sinceNew = 0
                } else {
                    sinceNew += 1
                    if sinceNew > 16 * seen.count + 64 { break }
                }
            }
        }

        var items: [Item] = []
        for (text, mirror) in ruleTexts {
            if Task.isCancelled { return [] }
            items.append(
                Item(
                    ruleText: text, mirrorTwin: mirror, initialConditionIndex: 0,
                    initialCondition: .blank))
            guard scope.extraInitialConditions > 0 else { continue }
            for index in 1...min(64, scope.extraInitialConditions) {
                guard let condition = initialCondition(for: scope, ruleText: text, index: index)
                else { break }
                items.append(
                    Item(
                        ruleText: text, mirrorTwin: mirror, initialConditionIndex: index,
                        initialCondition: condition))
            }
        }
        return items
    }

    /// The initial condition of one survey row — index 0 is the blank §2.5
    /// start; higher indices are seeded random regions around the start,
    /// uniform over the rule's symbols (blank included), deterministic per
    /// (survey seed, rule, index). Lets a saved document rebuild one row's
    /// start on demand instead of re-enumerating its whole scope (F060).
    public static func initialCondition(
        for scope: SurveyScope, ruleText text: String, index: Int
    ) -> InitialCondition? {
        guard index >= 0 else { return nil }
        guard index > 0 else { return .blank }
        guard index <= scope.extraInitialConditions, let rule = try? RuleText.detect(text).rule
        else { return nil }
        return seededStart(scope, text, index, rule.symbolCount)
    }

    private static func seededStart(_ scope: SurveyScope, _ text: String, _ index: Int, _ symbols: Int)
        -> InitialCondition
    {
        var seed = scope.initialConditionSeed &+ UInt64(index) &* 0x9E37_79B9_7F4A_7C15
        for byte in text.utf8 { seed = (seed &* 31) &+ UInt64(byte) }
        let region = RandomRegion(
            rect: CellRect(minX: -16, minY: -16, maxX: 16, maxY: 16),
            weights: [Double](repeating: 1, count: symbols),
            seed: seed)
        return InitialCondition(components: [.randomRegion(region)])
    }

    /// Only the distinct rules are materialised. Seeded starts are built
    /// when a worker is available, in exactly the same order as items(for:).
    public struct Plan: Sendable {
        private let scope: SurveyScope
        private let starts: Int
        private let rules: [(item: Item, symbols: Int)]
        private let rank: [String: Int]
        public var count: Int { rules.count * starts }

        public init(scope: SurveyScope) {
            self.scope = scope
            starts = 1 + min(64, max(0, scope.extraInitialConditions))
            var base = scope
            base.extraInitialConditions = 0
            var ordered: [(Item, Int)] = []
            var indices: [String: Int] = [:]
            for item in SurveyRunner.items(for: base) {
                if Task.isCancelled { break }
                guard let rule = try? RuleText.detect(item.ruleText).rule else { continue }
                indices[item.ruleText] = ordered.count
                ordered.append((item, rule.symbolCount))
            }
            rules = ordered
            rank = indices
        }

        public subscript(position: Int) -> Item {
            let (item, symbols) = rules[position / starts]
            let index = position % starts
            guard index > 0 else { return item }
            return Item(ruleText: item.ruleText, mirrorTwin: item.mirrorTwin, initialConditionIndex: index,
                initialCondition: seededStart(scope, item.ruleText, index, symbols))
        }

        public func ordered(_ rows: [SurveyRow]) -> [SurveyRow] {
            rows.sorted {
                (rank[$0.ruleText] ?? Int.max, $0.initialConditionIndex)
                    < (rank[$1.ruleText] ?? Int.max, $1.initialConditionIndex)
            }
        }
    }

    // MARK: Classification

    /// The readout classification keys off: a live highway on ANY head
    /// outranks a bounded cycle on a lower-id head (M8 review — a spawned
    /// head's highway must not be shadowed).
    static func chosenHighwayReadout(_ simulator: Simulator) -> HighwayReadout? {
        guard let highways = simulator.detectorReadout?.highways, !highways.isEmpty else {
            return nil
        }
        return (highways.first { !$0.readout.isBoundedCycle } ?? highways[0]).readout
    }

    static func classify(
        simulator: Simulator, haltStep: UInt64?,
        symmetryEvents: Int, lastSymmetryStep: UInt64?, lastSymmetryKind: SymmetryKind?
    ) -> SurveyClassification {
        if let haltStep, simulator.isDead {
            return .halted(step: haltStep)
        }
        if let live = chosenHighwayReadout(simulator) {
            if live.isBoundedCycle {
                return .boundedCycle(period: live.period)
            }
            return .highway(
                period: live.period, driftX: live.drift.x, driftY: live.drift.y,
                onset: live.detectedAtStep)
        }
        // Recency is measured against the steps the run actually got — a
        // wall-clock-truncated run must still be classifiable (M8 review).
        if symmetryEvents >= 8, let last = lastSymmetryStep, let kind = lastSymmetryKind,
            last >= max(1, simulator.stepCount) / 16
        {
            return .recurrentSymmetry(kind: kind, events: symmetryEvents, lastStep: last)
        }
        return .unresolved
    }

    /// Least-squares slope of log(bbox area) vs log(step) over samples with
    /// step ≥ 64 (the growth exponent column).
    static func growthExponent(_ series: [GrowthSample]) -> Double? {
        let points = series.filter { $0.step >= 64 && $0.trackBoundingBoxArea > 0 }
            .map { (log(Double($0.step)), log(Double($0.trackBoundingBoxArea))) }
        guard points.count >= 4 else { return nil }
        let n = Double(points.count)
        let sumX = points.reduce(0) { $0 + $1.0 }
        let sumY = points.reduce(0) { $0 + $1.1 }
        let sumXX = points.reduce(0) { $0 + $1.0 * $1.0 }
        let sumXY = points.reduce(0) { $0 + $1.0 * $1.1 }
        let denominator = n * sumXX - sumX * sumX
        guard denominator > 0 else { return nil }
        return (n * sumXY - sumX * sumY) / denominator
    }

    // MARK: Running

    /// The simulator a survey item runs in: no undo ring — nothing in a
    /// survey ever steps back, and the default 2²⁴-entry ring cost every
    /// non-reversible item ~25% of its time and up to ~140 MB of dead
    /// history per concurrent item (review F038).
    @_spi(Testing) public static func makeSimulator(
        for item: Item, budget: SurveyBudget
    ) -> Simulator? {
        guard let rule = try? RuleText.detect(item.ruleText).rule else { return nil }
        return try? Simulator(
            rule: rule, initialCondition: item.initialCondition,
            headCap: budget.maxHeads, undoCapacity: 0)
    }

    /// Runs one item to its budget. Synchronous; call from a pool task.
    public static func runItem(_ item: Item, budget: SurveyBudget) -> SurveyRow? {
        guard let simulator = makeSimulator(for: item, budget: budget) else { return nil }
        simulator.attachDetectors(.standard)

        func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds)
                + Double(duration.components.attoseconds) * 1e-18
        }

        let start = ContinuousClock.now
        var haltStep: UInt64?
        var symmetryEvents = 0
        var lastSymmetryStep: UInt64?
        var lastSymmetryKind: SymmetryKind?
        // Chunks adapt to measured wall time (the M5/M6 batch-floor lesson:
        // per-step cost scales with live heads, and a fixed 2¹⁶-step chunk
        // would pin cancellation and the wall-clock valve for minutes on a
        // spawn-heavy rule). Counts and detections are chunk-independent,
        // so the pinned classifications don't depend on machine speed.
        var chunk = 256
        while simulator.stepCount < budget.maxSteps, !simulator.isDead {
            if Task.isCancelled { return nil }
            let batch = Int(min(UInt64(chunk), budget.maxSteps - simulator.stepCount))
            let chunkStart = ContinuousClock.now
            simulator.step(batch)
            let chunkSeconds = seconds(ContinuousClock.now - chunkStart)
            if chunkSeconds < 0.02 {
                chunk = min(chunk * 2, 1 << 16)
            } else if chunkSeconds > 0.1 {
                chunk = max(chunk / 4, 1)
            }
            for event in simulator.drainEvents() {
                switch event {
                case .symmetryDetected(let step, let kind):
                    symmetryEvents += 1
                    lastSymmetryStep = step
                    lastSymmetryKind = kind
                case .headHalted(_, let step, _):
                    haltStep = step
                default:
                    break
                }
            }
            if seconds(ContinuousClock.now - start) > budget.wallClockSeconds {
                break
            }
        }
        // A cancelled run reports nothing — the O(track) measures below
        // must not run for a result nobody will see.
        if Task.isCancelled { return nil }

        let classification = classify(
            simulator: simulator, haltStep: haltStep,
            symmetryEvents: symmetryEvents, lastSymmetryStep: lastSymmetryStep,
            lastSymmetryKind: lastSymmetryKind)
        let interesting: UInt64 =
            switch classification {
            case .halted(let step): step
            case .boundedCycle:
                chosenHighwayReadout(simulator)?.detectedAtStep ?? simulator.stepCount
            case .highway(_, _, _, let onset): onset
            case .recurrentSymmetry(_, _, let lastStep): lastStep
            case .unresolved: simulator.stepCount
            }
        let machineRule = simulator.rule
        return SurveyRow(
            ruleText: item.ruleText,
            antNumber: AntNumber.of(machineRule)?.decimal,
            mirrorTwin: item.mirrorTwin,
            reducesTo: machineRule.repetitionReduction,
            initialConditionIndex: item.initialConditionIndex,
            classification: classification,
            stepsRun: simulator.stepCount,
            trackCells: simulator.stats.distinctCellsVisited,
            growthExponent: growthExponent(simulator.growthSeries),
            cellEntropy: simulator.blockEntropy()?.cellEntropy,
            boxDimension: simulator.boxCountingDimension()?.dimension,
            interestingStep: interesting)
    }

    /// Runs a whole scope on a task pool (default cores − 2). Rows arrive
    /// in completion order via `onRow` (partial results usable
    /// immediately); the returned array is in the scope's stable order.
    /// Cancellation: cancel the surrounding task. `items` is the work list
    /// when the caller has already enumerated it (the app does so once,
    /// off the main actor — F060); nil enumerates the scope here.
    public static func run(
        scope: SurveyScope,
        budget: SurveyBudget,
        maxConcurrent: Int = max(1, ProcessInfo.processInfo.activeProcessorCount - 2),
        items: [Item]? = nil, plan: Plan? = nil,
        onRow: (@Sendable (SurveyRow, _ done: Int, _ total: Int) -> Void)? = nil
    ) async -> [SurveyRow] {
        let work = plan ?? (items == nil ? Plan(scope: scope) : nil)
        let total = items?.count ?? work?.count ?? 0
        guard !Task.isCancelled else { return [] }
        let counter = SurveyCounter()
        var indexed: [(Int, SurveyRow)] = []
        await withTaskGroup(of: (Int, SurveyRow?).self) { group in
            var next = 0
            func enqueue(_ index: Int) {
                guard let item = items?[index] ?? work?[index] else { return }
                group.addTask {
                    let row = runItem(item, budget: budget)
                    return (index, row)
                }
            }
            while next < min(max(1, maxConcurrent), total), !Task.isCancelled {
                enqueue(next)
                next += 1
            }
            while let (index, row) = await group.next() {
                if let row {
                    let done = await counter.increment()
                    onRow?(row, done, total)
                    indexed.append((index, row))
                }
                if next < total, !Task.isCancelled {
                    enqueue(next)
                    next += 1
                }
            }
        }
        return indexed.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

/// Completion counter for progress callbacks (actor: rows finish on
/// arbitrary pool tasks).
private actor SurveyCounter {
    private var count = 0
    func increment() -> Int {
        count += 1
        return count
    }
}
