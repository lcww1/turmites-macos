import Foundation

/// One explicitly placed (drawn) cell.
public struct PlacedCell: Hashable, Codable, Sendable {
    public var x: Int32
    public var y: Int32
    public var symbol: UInt8

    public init(x: Int32, y: Int32, symbol: UInt8) {
        self.x = x
        self.y = y
        self.symbol = symbol
    }
}

/// A seeded random region — SPEC.md §4.6: "seeded random region (per-symbol
/// weights, rect, seed)". Deterministic: cells are filled in reading order
/// (y from maxY down to minY, x from minX to maxX) from a SplitMix64 stream.
public struct RandomRegion: Hashable, Codable, Sendable {
    public var rect: CellRect
    /// Relative weight per symbol, indexed by symbol value (0 = blank).
    /// Missing trailing entries weigh 0.
    public var weights: [Double]
    public var seed: UInt64

    public init(rect: CellRect, weights: [Double], seed: UInt64) {
        self.rect = rect
        self.weights = weights
        self.seed = seed
    }
}

/// A seeded random population of heads (M6: Turk's SIR simulation places one
/// turmite per ten cells with random headings and weighted initial states).
/// Deterministic: cells of the rect are visited in reading order (y from
/// maxY down to minY, x from minX to maxX) from a SplitMix64 stream; each
/// cell gets a head with probability `density`, a uniformly random heading,
/// and a state drawn from `stateWeights` (index 0 = state 1). Ids continue
/// after the heads already resolved.
public struct RandomHeads: Hashable, Codable, Sendable {
    public var rect: CellRect
    /// Probability that a cell receives a head, 0…1.
    public var density: Double
    /// Relative weight per 1-based state (index 0 = state 1); missing
    /// trailing entries weigh 0.
    public var stateWeights: [Double]
    public var seed: UInt64

    public init(rect: CellRect, density: Double, stateWeights: [Double], seed: UInt64) {
        self.rect = rect
        self.density = density
        self.stateWeights = stateWeights
        self.seed = seed
    }
}

/// One composable layer of an initial condition (§4.6: blank | pattern |
/// seeded random region | drawn cells; composable — later layers overwrite
/// earlier ones where they place a cell). A `.pattern` layer contributes
/// only its non-blank cells — its `.`/`a` cells are transparent, never
/// erasers (Turk's Appendix-3 grids mean exactly that) — while `.cells` and
/// `.randomRegion` layers can erase with symbol 0 (QUESTIONS.md Q26, review
/// F276).
public enum InitialComponent: Hashable, Codable, Sendable {
    /// Pattern text (§4.6); contributes its non-blank cells and its
    /// header's heads.
    case pattern(String)
    case randomRegion(RandomRegion)
    case cells([PlacedCell])
    /// A seeded random population of heads (M6, SIR).
    case randomHeads(RandomHeads)
}

/// Resolution failures for initial conditions.
public enum InitialConditionError: Error, Equatable, Sendable {
    case symbolOutOfRange(symbol: UInt8, symbolCount: Int)
    case badWeights(String)
    case patternParseFailed(RuleParseError)
    /// A rect with min > max on either axis (a hand-edited document) would
    /// trap in a ClosedRange; it is rejected here instead.
    case invalidRect(CellRect)
    /// §7.8 never-crash policy: a random region materialises every cell of
    /// its rect eagerly, so the rect is capped rather than allowed to hang
    /// the resolver or exhaust memory.
    case regionTooLarge(cells: Int, limit: Int)
    /// The same policy for heads (review F275): a dense `randomHeads`
    /// population, pattern heads and the explicit list together may not
    /// exceed the limit (the engine's own live-head cap by default).
    case tooManyHeads(count: Int, limit: Int)
    /// A head whose state the rule does not have (`validate` only — the
    /// resolver checks symbols; the Lab checks states before it commits a
    /// condition, review F121).
    case headStateOutOfRange(state: UInt8, stateCount: Int)
}

/// A complete initial condition: layered components plus explicitly listed
/// heads. If neither the components nor `heads` provide any head, the
/// default head (§2.5: at (0,0), facing North, state 1) applies — the
/// format has no head-less world, so a halted world's exported pattern
/// re-imports with one head at the origin (QUESTIONS.md Q26, review F273).
public struct InitialCondition: Hashable, Codable, Sendable {
    public var components: [InitialComponent]
    public var heads: [Head]

    public init(components: [InitialComponent] = [], heads: [Head] = []) {
        self.components = components
        self.heads = heads
    }

    public static let blank = InitialCondition()

    /// Cells a random region or head population may cover (§7.8).
    static let regionCellLimit = 1 << 24

    /// Materialises cells and heads. Deterministic for a given value.
    /// `headLimit` caps the resolved population (QUESTIONS.md Q8 governs
    /// spawns; this is the initial-condition counterpart, checked while
    /// sampling so the refusal costs O(limit), not O(area)). Honours task
    /// cancellation between rows of a region or population and every few
    /// thousand placed cells (`CancellationError`): the Lab builds worlds
    /// off the main actor and a superseded build must stop allocating
    /// (post-batch review of Batch 4).
    public func resolve(
        symbolCount: Int, headLimit: Int = 1 << 20, topology: Topology = .infinite
    ) throws -> (cells: [CellCoord: UInt8], heads: [Head]) {
        var cells: [CellCoord: UInt8] = [:]
        var resolvedHeads: [Head] = []

        func admit(_ count: Int) throws {
            guard count <= headLimit else {
                throw InitialConditionError.tooManyHeads(count: count, limit: headLimit)
            }
        }

        func place(_ cell: CellCoord, _ symbol: UInt8) throws {
            guard Int(symbol) < symbolCount else {
                throw InitialConditionError.symbolOutOfRange(
                    symbol: symbol, symbolCount: symbolCount)
            }
            if symbol == 0 {
                cells.removeValue(forKey: cell)
            } else {
                cells[cell] = symbol
            }
        }

        // Keep the legacy reading-order tie break for an imported base.
        // Pencil layers are later explicit assignments, including erasures.
        // Fold the base once before applying them, just as a live edit does.
        // Head-only layers have no bearing on which cell assignments
        // are overrides. A first, standalone cell list is a legacy base.
        let overlayStart = max(1, components.lastIndex {
            switch $0 {
            case .cells, .randomHeads: false
            case .pattern, .randomRegion: true
            }
        }.map { $0 + 1 } ?? 0)
        let wraps = topology != .infinite && topology.isValid
        for (layer, component) in components.enumerated() {
            if wraps, layer == overlayStart {
                cells = topology.canonicalCells(cells)
            }
            switch component {
            case .pattern(let text):
                let pattern = try Self.parsePattern(text)
                for (cell, symbol) in pattern.cells.sorted(by: {
                    ($0.key.y, $0.key.x) > ($1.key.y, $1.key.x)
                }) {
                    try place(cell, symbol)
                }
                try admit(resolvedHeads.count + pattern.heads.count)
                resolvedHeads.append(contentsOf: pattern.heads)

            case .randomRegion(let region):
                try Self.check(region, symbolCount: symbolCount)
                let total = region.weights.reduce(0, +)
                var rng = SplitMix64(seed: region.seed)
                let rect = region.rect
                for y in stride(from: rect.maxY, through: rect.minY, by: -1) {
                    if Task.isCancelled { throw CancellationError() }
                    for x in rect.minX...rect.maxX {
                        // 53-bit uniform in [0, 1).
                        let u = Double(rng.next() >> 11) * 0x1p-53 * total
                        var cumulative = 0.0
                        var chosen = region.weights.count - 1
                        for (symbol, weight) in region.weights.enumerated() {
                            cumulative += weight
                            if u < cumulative {
                                chosen = symbol
                                break
                            }
                        }
                        try place(CellCoord(x: x, y: y), UInt8(chosen))
                    }
                }

            case .randomHeads(let population):
                try Self.check(population)
                try resolvedHeads.append(
                    contentsOf: Self.sample(population, firstID: UInt32(resolvedHeads.count)) {
                        try admit(resolvedHeads.count + $0)
                    })

            case .cells(let placed):
                for (index, p) in placed.enumerated() {
                    if index & 4_095 == 0, Task.isCancelled { throw CancellationError() }
                    let cell = CellCoord(x: p.x, y: p.y)
                    try place(wraps && layer >= overlayStart ? topology.wrap(cell) : cell, p.symbol)
                }
            }
        }

        try admit(resolvedHeads.count + heads.count)
        resolvedHeads.append(contentsOf: heads)
        if resolvedHeads.isEmpty {
            resolvedHeads = [.initial]
        }
        if wraps, overlayStart >= components.count { cells = topology.canonicalCells(cells) }
        return (cells, resolvedHeads)
    }

    /// The head list `resolve` would produce — component heads (pattern
    /// headers, random populations) in component order, then the explicit
    /// list, then the default head when nothing supplied one — WITHOUT
    /// materialising any cells. The Lab's start centre, Truchet home cell
    /// and default comparison flip need the engine's own first head and
    /// its head count (review F106: a pattern's header heads live only in
    /// the resolved condition), and a large random region must not be
    /// rebuilt to find them.
    public func resolveHeads(headLimit: Int = 1 << 20) throws -> [Head] {
        var resolvedHeads: [Head] = []
        func admit(_ count: Int) throws {
            guard count <= headLimit else {
                throw InitialConditionError.tooManyHeads(count: count, limit: headLimit)
            }
        }
        for component in components {
            switch component {
            case .pattern(let text):
                let pattern = try Self.parsePattern(text)
                try admit(resolvedHeads.count + pattern.heads.count)
                resolvedHeads.append(contentsOf: pattern.heads)
            case .randomHeads(let population):
                try Self.check(population)
                try resolvedHeads.append(
                    contentsOf: Self.sample(population, firstID: UInt32(resolvedHeads.count)) {
                        try admit(resolvedHeads.count + $0)
                    })
            case .randomRegion, .cells:
                break
            }
        }
        try admit(resolvedHeads.count + heads.count)
        resolvedHeads.append(contentsOf: heads)
        return resolvedHeads.isEmpty ? [.initial] : resolvedHeads
    }

    /// Everything `resolve` would refuse — a symbol the rule lacks, bad
    /// weights, an inverted or oversized rect, too many heads — plus a head
    /// state the rule lacks, checked without materialising a single cell
    /// (a `.cells` layer is scanned, never copied). The Lab validates
    /// before it commits a condition, so a failure never blanks the run or
    /// the typed draft (review F121). Throws the same errors `resolve`
    /// throws for the same inputs, with `headStateOutOfRange` on top.
    public func validate(symbolCount: Int, stateCount: Int, headLimit: Int = 1 << 20) throws {
        for component in components {
            switch component {
            case .pattern(let text):
                let pattern = try Self.parsePattern(text)
                if let bad = pattern.cells.values.first(where: { Int($0) >= symbolCount }) {
                    throw InitialConditionError.symbolOutOfRange(
                        symbol: bad, symbolCount: symbolCount)
                }
            case .randomRegion(let region):
                try Self.check(region, symbolCount: symbolCount)
            case .randomHeads(let population):
                try Self.check(population)
            case .cells(let placed):
                if let bad = placed.first(where: { Int($0.symbol) >= symbolCount }) {
                    throw InitialConditionError.symbolOutOfRange(
                        symbol: bad.symbol, symbolCount: symbolCount)
                }
            }
        }
        let heads = try resolveHeads(headLimit: headLimit)
        if let bad = heads.first(where: { $0.state < 1 || Int($0.state) > stateCount }) {
            throw InitialConditionError.headStateOutOfRange(state: bad.state, stateCount: stateCount)
        }
    }

    // MARK: Shared checks and sampling

    private static func parsePattern(_ text: String) throws -> Pattern {
        do {
            return try PatternCodec.parse(text)
        } catch let error as RuleParseError {
            throw InitialConditionError.patternParseFailed(error)
        }
    }

    /// Weights must be finite and ≥ 0 with a positive sum: `Double("inf")`
    /// passed the old checks, resolved (every cell took the last symbol)
    /// and then made every JSON encode of the document throw — Save did
    /// nothing and the autosave stopped (review F186).
    private static func checkWeights(_ weights: [Double], what: String) throws {
        guard !weights.isEmpty, weights.allSatisfy({ $0.isFinite && $0 >= 0 }),
            weights.contains(where: { $0 > 0 })
        else {
            throw InitialConditionError.badWeights("\(what) must be finite and ≥ 0 with a positive sum")
        }
    }

    private static func checkRect(_ rect: CellRect) throws {
        guard rect.minX <= rect.maxX, rect.minY <= rect.maxY else {
            throw InitialConditionError.invalidRect(rect)
        }
        let (area, overflow) = rect.width.multipliedReportingOverflow(by: rect.height)
        guard !overflow, area <= regionCellLimit else {
            throw InitialConditionError.regionTooLarge(
                cells: overflow ? .max : area, limit: regionCellLimit)
        }
    }

    private static func check(_ region: RandomRegion, symbolCount: Int) throws {
        try checkWeights(region.weights, what: "weights")
        try checkRect(region.rect)
        guard region.weights.count <= symbolCount else {
            throw InitialConditionError.symbolOutOfRange(
                symbol: UInt8(clamping: region.weights.count - 1),
                symbolCount: symbolCount)
        }
    }

    private static func check(_ population: RandomHeads) throws {
        try checkWeights(population.stateWeights, what: "state weights")
        guard population.density.isFinite, population.density >= 0, population.density <= 1
        else {
            throw InitialConditionError.badWeights("head density must lie in 0…1")
        }
        try checkRect(population.rect)
    }

    /// The deterministic head population of a `randomHeads` layer: cells of
    /// the rect in reading order, one SplitMix64 stream, ids from `firstID`.
    /// `admit` is called with the running count before each head is added.
    private static func sample(
        _ population: RandomHeads, firstID: UInt32, admit: (Int) throws -> Void
    ) throws -> [Head] {
        var heads: [Head] = []
        let total = population.stateWeights.reduce(0, +)
        var rng = SplitMix64(seed: population.seed)
        let rect = population.rect
        var nextID = firstID
        for y in stride(from: rect.maxY, through: rect.minY, by: -1) {
            if Task.isCancelled { throw CancellationError() }
            for x in rect.minX...rect.maxX {
                let roll = Double(rng.next() >> 11) * 0x1p-53
                guard roll < population.density else { continue }
                let direction = Direction(rawValue: UInt8(rng.next() & 3))!
                let u = Double(rng.next() >> 11) * 0x1p-53 * total
                var cumulative = 0.0
                var chosen = population.stateWeights.count - 1
                for (index, weight) in population.stateWeights.enumerated() {
                    cumulative += weight
                    if u < cumulative {
                        chosen = index
                        break
                    }
                }
                try admit(heads.count + 1)
                heads.append(
                    Head(
                        id: nextID, position: CellCoord(x: x, y: y), direction: direction,
                        state: UInt8(clamping: chosen + 1)))
                nextID += 1
            }
        }
        return heads
    }
}

/// Errors thrown by the `.turmite` document codec.
public enum ExperimentDocumentError: Error, Equatable, Sendable {
    case unsupportedFormatVersion(Int)
}

/// A user note in the event log, saved with the experiment (§6.4, review
/// F194/F293): the step it was written at and its text.
public struct LogNote: Hashable, Codable, Sendable {
    public var step: UInt64
    public var text: String

    public init(step: UInt64, text: String) {
        self.step = step
        self.text = text
    }
}

/// One explicit, opaque sRGB colour. State and heading are independent of
/// the substrate index, including index zero (the blank background).
public struct SymbolColour: Hashable, Codable, Sendable {
    public let index: UInt8
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(index: UInt8, red: UInt8, green: UInt8, blue: UInt8) {
        self.index = index
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// The shared experiment model — SPEC.md §3, §4.6. Saves/loads as `.turmite`
/// JSON: {formatVersion, rule (text form), initial, topology, palette, symbolColours, notes,
/// log, step, headCap, capAnnounced, digest, state, savedWith, name,
/// createdAt}; versioned. Format version 2 (fix phase Batch 4) added `log`,
/// the Log tab's user notes; a v1 file decodes with an empty log
/// (QUESTIONS.md Q27). Format version 3 added the saved POSITION (Q29):
/// `step`, the head cap and cap-episode latch when the rule can spawn, a
/// digest of the world, the engine's own checkpoint as `state` when it fits
/// the writer's valve, and the writing app's version. Older files decode
/// with step 0 and none of the rest.
public struct ExperimentDocument: Hashable, Codable, Sendable {
    /// Automatic palettes still write v3. v4 prevents an older app from
    /// silently discarding a custom palette when it resaves the experiment.
    public static let automaticFormatVersion = 3
    public static let currentFormatVersion = 4

    public var formatVersion: Int
    public var name: String
    /// Any accepted rule text form (§2.4) — table, rule string, or ant number.
    public var rule: String
    public var initial: InitialCondition
    public var topology: Topology
    public var palette: String
    public private(set) var symbolColours: [SymbolColour]?
    public private(set) var ignoredInvalidColours = false

    public func automaticPaletteCopy() -> Self {
        var copy = self
        copy.formatVersion = Self.automaticFormatVersion
        copy.symbolColours = nil
        copy.ignoredInvalidColours = false
        return copy
    }
    public var notes: String
    /// The Log tab's user notes with their steps (format version 2).
    public var log: [LogNote]
    /// The step the document was saved at (format version 3): a reader
    /// installs `state` when it carries one, else re-runs the initial
    /// condition to here.
    public var step: UInt64
    /// The head cap in force when the rule can spawn — the cap shapes such
    /// a run, so it is part of the experiment (nil: the reader's own cap).
    public var headCap: Int?
    /// The cap-episode latch at `step` for a rule that can spawn: true when
    /// a cap episode is open and the writer has announced it. Carried
    /// beside `state` because the checkpoint's byte formats are frozen
    /// without it; a reader hands it to the restored world so the run
    /// announces exactly what the writer would have (nil: derived from
    /// the population — Q29).
    public var capAnnounced: Bool?
    /// `Simulator.digest()` at `step`, as 16 hex digits (a string: JSON
    /// tools mangle 64-bit numbers); nil when the writer skipped it.
    public var digest: String?
    /// The engine checkpoint at `step` (`Simulator.checkpointData()`),
    /// LZFSE-compressed by the app; nil for a world past the writer's valve.
    public var state: Data?
    /// The writing app's version — forensics for a digest mismatch.
    public var savedWith: String?
    public var createdAt: Date

    public init(
        name: String,
        rule: String,
        initial: InitialCondition = .blank,
        topology: Topology = .infinite,
        palette: String = "Paper",
        symbolColours: [SymbolColour] = [],
        notes: String = "",
        log: [LogNote] = [],
        step: UInt64 = 0,
        headCap: Int? = nil,
        capAnnounced: Bool? = nil,
        digest: String? = nil,
        state: Data? = nil,
        savedWith: String? = nil,
        createdAt: Date
    ) {
        self.formatVersion = Self.automaticFormatVersion
        self.name = name
        self.rule = rule
        self.initial = initial
        self.topology = topology
        self.palette = palette
        self.notes = notes
        self.log = log
        self.step = step
        self.headCap = headCap
        self.capAnnounced = capAnnounced
        self.digest = digest
        self.state = state
        self.savedWith = savedWith
        self.createdAt = createdAt
        if !symbolColours.isEmpty {
            applyColours(symbolColours)
            if self.symbolColours != nil { self.formatVersion = Self.currentFormatVersion }
        }
    }

    private mutating func applyColours(_ input: [SymbolColour]) {
        guard input.count <= 256, let count = try? machineRule().symbolCount else {
            ignoredInvalidColours = true
            return
        }
        var seen = Set<UInt8>()
        let valid = input.filter { Int($0.index) < count && seen.insert($0.index).inserted }
        if valid.count != input.count { ignoredInvalidColours = true }
        symbolColours = valid.isEmpty ? nil : valid.sorted { $0.index < $1.index }
    }

    private enum CodingKeys: String, CodingKey {
        case formatVersion, name, rule, initial, topology, palette, symbolColours, notes, log
        case step, headCap, capAnnounced, digest, state, savedWith, createdAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try container.decode(Int.self, forKey: .formatVersion)
        name = try container.decode(String.self, forKey: .name)
        rule = try container.decode(String.self, forKey: .rule)
        initial = try container.decode(InitialCondition.self, forKey: .initial)
        topology = try container.decode(Topology.self, forKey: .topology)
        palette = try container.decode(String.self, forKey: .palette)
        notes = try container.decode(String.self, forKey: .notes)
        // Absent in format version 1.
        log = try container.decodeIfPresent([LogNote].self, forKey: .log) ?? []
        // Absent before format version 3 (and `step` in a hand-edited v3).
        step = try container.decodeIfPresent(UInt64.self, forKey: .step) ?? 0
        headCap = try container.decodeIfPresent(Int.self, forKey: .headCap)
        capAnnounced = try container.decodeIfPresent(Bool.self, forKey: .capAnnounced)
        digest = try container.decodeIfPresent(String.self, forKey: .digest)
        state = try container.decodeIfPresent(Data.self, forKey: .state)
        savedWith = try container.decodeIfPresent(String.self, forKey: .savedWith)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        // Recover valid entries independently. Cosmetic damage must never
        // prevent a sound world or its notes from opening.
        if formatVersion >= 4, container.contains(.symbolColours) {
            do {
                var list = try container.nestedUnkeyedContainer(forKey: .symbolColours)
                guard let n = list.count, n <= 256 else { ignoredInvalidColours = true; return }
                var valid: [SymbolColour] = []
                while !list.isAtEnd {
                    let element = try list.superDecoder()
                    if let colour = try? SymbolColour(from: element) { valid.append(colour) }
                    else { ignoredInvalidColours = true }
                }
                applyColours(valid)
            } catch { ignoredInvalidColours = true }
        }
    }

    /// The digest as a number; nil when absent or not 16 hex digits.
    public var digestValue: UInt64? {
        guard let digest, digest.count == 16 else { return nil }
        return UInt64(digest, radix: 16)
    }

    /// The canonical text form of a digest (`%016llx`).
    public static func digestString(_ value: UInt64) -> String {
        let hex = String(value, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    public func machineRule() throws -> MachineRule {
        try RuleText.detect(rule).rule
    }

    /// Stable, human-diffable JSON (sorted keys, ISO 8601 dates).
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> ExperimentDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(ExperimentDocument.self, from: data)
        guard document.formatVersion <= currentFormatVersion else {
            throw ExperimentDocumentError.unsupportedFormatVersion(document.formatVersion)
        }
        return document
    }
}
