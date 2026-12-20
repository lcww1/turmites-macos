/// Errors thrown when assembling a simulator.
public enum SimulatorError: Error, Equatable, Sendable {
    case invalidTopology
    case cellSymbolOutOfRange(CellCoord)
    case headStateOutOfRange(Head)
    case headCapTooSmall(Int)
    /// More initial heads than the live-head cap (review F275): the cap
    /// bounds the whole population, not only spawns (Checkpoint restore
    /// already enforced this).
    case tooManyInitialHeads(count: Int, cap: Int)
}

/// The optimised engine — SPEC.md §4.2–§4.3.
///
/// Executes §2.1's two-phase step with two code paths: a specialised
/// single-head fast path (with one head the two-phase semantics collapse to
/// the classic read–write–turn–move–state loop) and a general multi-head
/// path with phase buffering, Turk's agreement rule, and spawns. The path is
/// chosen per batch by head count; §11.1's tests pin both against the naïve
/// reference stepper and each other.
///
/// Not Sendable: a simulator is owned by one execution context (the
/// `SimulationController` actor in the app).
public final class Simulator {
    public let rule: MachineRule
    public let topology: Topology
    /// Live-head cap (SPEC.md §7, QUESTIONS.md Q8).
    public let headCap: Int

    /// Live heads in creation (id) order.
    public internal(set) var heads: [Head] = []
    /// Completed steps.
    public internal(set) var stepCount: UInt64 = 0
    /// The run's first initial head ("home" — Truchet contours and the
    /// centre-on-start control anchor here); nil for headless starts.
    public internal(set) var initialFirstHead: Head?

    let compiled: CompiledRule
    enum Storage {
        case sparse(SparseGrid)
        case torus(TorusGrid)
    }
    let storage: Storage

    // Torus parameters cached for the hot loop (0 when infinite).
    let torusWidth: Int32
    let torusHeight: Int32

    // Incremental statistics (§4.2).
    var haltedHeadCount = 0
    var spawnedHeadCount = 0
    var distinctCellsVisited = 0
    /// The track bounding box. After a ring-path step-back it is recomputed
    /// from the restored track plane on the next read (Q2 as amended —
    /// review F036: the stale high-water box fed the symmetry detector's
    /// mirror centre, so a symmetric state was not re-detected after
    /// stepping back over it). O(track) once per step-back call, never per
    /// step; the algebraic path keeps its high-water box (its track is
    /// high-water too).
    var trackBoundingBox: CellRect? {
        get {
            if trackBoundingBoxStale { recomputeTrackBoundingBox() }
            return storedTrackBoundingBox
        }
        set {
            storedTrackBoundingBox = newValue
            trackBoundingBoxStale = false
        }
    }
    private var storedTrackBoundingBox: CellRect?
    var trackBoundingBoxStale = false
    var symbolCounts: [Int]
    var nextHeadID: UInt32 = 0
    /// The id-space announcement (review F311), re-armed only by an undo
    /// that rewinds `nextHeadID` below the limit.
    var idExhaustionAnnounced = false
    /// Head-cap episode latch (QUESTIONS.md Q8 as amended by the fix phase,
    /// review F001): the first suppressed spawn announces a cap episode;
    /// later suppressions in the same episode are silent. A successful
    /// spawn, or a live count that drops below the cap, re-arms it. Undo
    /// restores it from the step record, so a replay re-announces exactly
    /// what the uninterrupted run announced.
    var capAnnounced = false
    /// Cap episodes begun so far — monotone, like `boundaryHaltCount`; the
    /// controller pauses once per newly observed episode (SPEC §7's
    /// "halt-on-cap with event").
    public private(set) var headCapEpisodeCount = 0

    /// Dirty-tracking generation, bumped once per `step(_:)`/`stepBack(_:)`
    /// call. Starts at 1 so initial cells and visits are dirty relative to
    /// generation 0.
    var generation: UInt64 = 1
    /// Trail-age epoch (§5.2, review F016): bumped by every rewind and
    /// re-enable instead of zeroing every age plane, so a step-back is O(1)
    /// in aged tiles and the next pull carries only the rewound tiles. A
    /// tile's plane behind the epoch reads as cleared (`TileSnapshot.ages`
    /// nil) and is zeroed lazily on its next visit; the torus clears its
    /// single plane eagerly.
    public private(set) var trailEpoch: UInt64 = 1

    var pendingEvents: [SimulationEvent] = []

    /// The §4.5 detector layer; nil (the default) costs one predicted
    /// branch per step. Attach via `attachDetectors(_:)`.
    var detectors: DetectorSuite?

    /// Undo ring (§4.4) — created unless the run qualifies for algebraic
    /// reversal (reversible rule AND a single initial head; reversible rules
    /// cannot spawn, so such runs stay single-head forever), or recording was
    /// disabled by `undoCapacity ≤ 0` (a §7.8 memory remedy).
    var undoRing: UndoRing?
    var recordingDisabled = false

    // Reused scratch for the general path — no allocation per step (§4.3).
    private var scratchEntries: [UInt64] = []
    private var scratchStartX: [Int32] = []
    private var scratchStartY: [Int32] = []
    private var scratchStartDir: [UInt8] = []
    private var scratchReadSymbol: [UInt8] = []
    private var writeIntents: [CellCoord: UInt16] = [:]
    private static let conflictFlag: UInt16 = 0x8000

    /// Test hook (§11.1): forces the general path even with one head so the
    /// two paths can be cross-checked. SPI so it never surfaces in the app.
    @_spi(Testing) public var forceGeneralPath = false

    // MARK: Init

    public init(
        rule: MachineRule,
        cells: [CellCoord: UInt8] = [:],
        heads initialHeads: [Head] = [.initial],
        topology: Topology = .infinite,
        headCap: Int = 1 << 20,
        undoCapacity: Int = 1 << 24,
        undoByteBudget: Int = 512 << 20
    ) throws {
        guard topology.isValid else { throw SimulatorError.invalidTopology }
        guard headCap >= 1 else { throw SimulatorError.headCapTooSmall(headCap) }
        guard initialHeads.count <= headCap else {
            throw SimulatorError.tooManyInitialHeads(count: initialHeads.count, cap: headCap)
        }
        self.rule = rule
        self.topology = topology
        self.headCap = headCap
        self.compiled = CompiledRule(rule)
        switch topology {
        case .infinite:
            storage = .sparse(SparseGrid())
            torusWidth = 0
            torusHeight = 0
        case .torus(let w, let h):
            storage = .torus(TorusGrid(width: w, height: h))
            torusWidth = Int32(w)
            torusHeight = Int32(h)
        }
        symbolCounts = [Int](repeating: 0, count: rule.symbolCount)

        let grid = anyGrid
        // Initial cells are applied in pattern reading order (rows from the
        // top, left to right), so two unwrapped cells that land on one
        // torus cell always resolve to the same survivor — the one read
        // later (lowest row, then rightmost) — instead of whichever the
        // per-process Dictionary order visited last (review F006; the
        // reference stepper applies the same order). The plane has no
        // collisions, so it skips the sort.
        let ordered: [(key: CellCoord, value: UInt8)]
        switch topology {
        case .infinite:
            ordered = Array(cells)
        case .torus:
            ordered = cells.sorted { a, b in
                a.key.y != b.key.y ? a.key.y > b.key.y : a.key.x < b.key.x
            }
        }
        for (cell, symbol) in ordered where symbol != 0 {
            guard Int(symbol) < rule.symbolCount else {
                throw SimulatorError.cellSymbolOutOfRange(cell)
            }
            let p = topology.wrap(cell)
            let old = grid.writeSymbol(symbol, p.x, p.y, generation: generation)
            if old != 0 { symbolCounts[Int(old)] -= 1 }
            symbolCounts[Int(symbol)] += 1
        }
        for (i, head) in initialHeads.enumerated() {
            guard head.state >= 1, Int(head.state) <= rule.stateCount else {
                throw SimulatorError.headStateOutOfRange(head)
            }
            var h = head
            h.id = UInt32(i)
            h.position = topology.wrap(h.position)
            heads.append(h)
            noteVisit(h.position.x, h.position.y, grid: grid)
        }
        nextHeadID = UInt32(initialHeads.count)
        initialFirstHead = heads.first

        // §4.4: algebraic reversal serves reversible single-head runs with no
        // recording overhead; everything else records into the undo ring.
        if !(rule.isReversible && initialHeads.count == 1) {
            if undoCapacity > 0 {
                undoRing = UndoRing(capacity: undoCapacity, byteBudget: undoByteBudget)
            } else {
                recordingDisabled = true
            }
        }
    }

    /// Builds a simulator from a composable initial condition (§4.6).
    /// `undoCapacity: 0` disables step-back recording — what comparison
    /// twins (QUESTIONS.md Q16) and survey items, which never step back,
    /// pass (review F032/F038).
    public convenience init(
        rule: MachineRule,
        initialCondition: InitialCondition,
        topology: Topology = .infinite,
        headCap: Int = 1 << 20,
        undoCapacity: Int = 1 << 24
    ) throws {
        let resolved = try initialCondition.resolve(symbolCount: rule.symbolCount, topology: topology)
        try self.init(
            rule: rule, cells: resolved.cells, heads: resolved.heads,
            topology: topology, headCap: headCap, undoCapacity: undoCapacity)
    }

    var anyGrid: any SimGrid {
        switch storage {
        case .sparse(let g): g
        case .torus(let g): g
        }
    }

    private func recomputeTrackBoundingBox() {
        trackBoundingBoxStale = false
        var box: CellRect?
        _ = forEachTrackedCell { x, y in
            let cell = CellCoord(x: x, y: y)
            if box == nil { box = CellRect(cell: cell) } else { box!.formUnion(cell) }
            return true
        }
        storedTrackBoundingBox = box
    }

    // MARK: Trail-age sweep (review F003)

    /// Age stamps are the low 32 bits of the visit step, so a cell last
    /// visited exactly 2³² steps ago read as freshly visited — at Release
    /// Max the whole trail re-lit in a wave every ~3.6 minutes. The sweep
    /// bounds the stored lag: every plane is visited once per 2²⁹-step
    /// window, amortised over the window's `step` calls, and any entry
    /// older than 2³¹ is clamped to a stale sentinel exactly 2³¹ behind, so
    /// both renderers' modular subtraction stays below 2³¹ and the fade
    /// saturates. A swept plane is stamped dirty so the mirror re-pulls it.
    static let ageSweepWindowShift: UInt64 = 29
    private var ageSweepWindow: UInt64 = 0
    private var ageSweepDone = false

    private func sweepTrailAges(executed: Int) {
        let window = stepCount >> Self.ageSweepWindowShift
        if window != ageSweepWindow {
            ageSweepWindow = window
            ageSweepDone = false
            anyGrid.resetAgeSweep()
        }
        guard !ageSweepDone, executed > 0 else { return }
        let planes = anyGrid.agePlaneCount
        guard planes > 0 else {
            ageSweepDone = true
            return
        }
        // ceil(planes · executed / 2²⁹): the window's calls sum to ≥ planes.
        let share = Double(planes) * Double(executed) / Double(1 << Self.ageSweepWindowShift)
        let budget = max(1, Int(min(share.rounded(.up), Double(planes))))
        let current = UInt32(truncatingIfNeeded: stepCount) &+ 1
        let remaining = anyGrid.sweepAges(
            currentAge: current, budget: budget, epoch: trailEpoch, generation: generation)
        ageSweepDone = !remaining
    }

    /// Forces a complete sweep now (tests; the amortised pass is the
    /// production path).
    @_spi(Testing) public func sweepTrailAgesNow() {
        guard trailAgesEnabled else { return }
        anyGrid.resetAgeSweep()
        let current = UInt32(truncatingIfNeeded: stepCount) &+ 1
        while anyGrid.sweepAges(
            currentAge: current, budget: 1 << 16, epoch: trailEpoch, generation: generation)
        {}
        ageSweepDone = true
    }

    @inline(__always)
    @discardableResult
    private func noteVisit(_ x: Int32, _ y: Int32, grid: any SimGrid) -> Bool {
        if grid.markTrack(x, y, generation: generation) {
            distinctCellsVisited += 1
            let cell = CellCoord(x: x, y: y)
            if trackBoundingBox == nil {
                trackBoundingBox = CellRect(cell: cell)
            } else {
                trackBoundingBox!.formUnion(cell)
            }
            detectors?.noteVisit(x, y)
            return true
        }
        return false
    }

    // MARK: Public surface

    public var isDead: Bool { heads.isEmpty }

    public func symbol(at p: CellCoord) -> UInt8 {
        let q = topology.wrap(p)
        switch storage {
        case .sparse(let g): return g.readSymbol(q.x, q.y)
        case .torus(let g): return g.readSymbol(q.x, q.y)
        }
    }

    public var stats: SimulationStats {
        var s = SimulationStats()
        s.stepCount = stepCount
        s.liveHeadCount = heads.count
        s.haltedHeadCount = haltedHeadCount
        s.spawnedHeadCount = spawnedHeadCount
        s.trackBoundingBox = trackBoundingBox
        s.distinctCellsVisited = distinctCellsVisited
        s.nonBlankCellCounts = symbolCounts
        return s
    }

    /// The run's whole approximate footprint for the §7.8 memory policy:
    /// the grid, the undo ring's records (invisible to the policy before
    /// review F013 — a 2-head colony hid ~1.6 GB of history behind a 50 MB
    /// grid) and the detector layer's pose rings.
    public var memoryFootprint: Int {
        gridFootprint.bytes + (undoRing?.totalBytes ?? 0) + (detectors?.footprintBytes ?? 0)
    }

    /// Approximate grid storage footprint — tile payloads plus per-tile
    /// overhead, and any trail-age planes — for the §7.8 memory budgets and
    /// the §10 memory benchmark.
    public var gridFootprint: (tileCount: Int, bytes: Int) {
        switch storage {
        case .sparse(let g):
            let perTile = Tile.cellCount + Tile.trackByteCount + 64
            return (g.tileCount, g.tileCount * perTile + g.ageBytes)
        case .torus(let g):
            let cells = Int(g.width) * Int(g.height)
            return (1, cells + (cells + 7) / 8 + g.ageBytes)
        }
    }

    /// Trail-age overlay support (§5.2): an optional per-cell plane holding
    /// the step of the most recent head visit. Zero cost while disabled —
    /// the hot loops branch on a batch-local copy of this flag, and no
    /// plane exists. Ages accumulate from the moment of enabling; the
    /// current heads' cells are stamped immediately so the overlay is never
    /// empty. Rewind clears the plane (a cell's previous visit time is
    /// unknowable backwards).
    public private(set) var trailAgesEnabled = false

    public func setTrailAges(enabled: Bool) {
        guard enabled != trailAgesEnabled else { return }
        trailAgesEnabled = enabled
        generation &+= 1
        // A re-enable starts a fresh epoch: planes a consumer kept from the
        // previous enablement must never be reused.
        trailEpoch &+= 1
        let gen = generation
        switch storage {
        case .sparse(let g): g.setTrail(enabled: enabled)
        case .torus(let g): g.setTrail(enabled: enabled)
        }
        guard enabled else { return }
        let stored = UInt32(truncatingIfNeeded: stepCount) &+ 1
        for head in heads {
            switch storage {
            case .sparse(let g):
                g.recordAge(
                    head.position.x, head.position.y, stored: stored, generation: gen,
                    epoch: trailEpoch)
            case .torus(let g):
                g.recordAge(
                    head.position.x, head.position.y, stored: stored, generation: gen,
                    epoch: trailEpoch)
            }
        }
    }

    func clearTrailAges() {
        guard trailAgesEnabled else { return }
        trailEpoch &+= 1
        if case .torus(let g) = storage {
            g.clearAges(generation: generation)
        }
    }

    /// Engine events since the last drain (halts, death, head cap).
    public func drainEvents() -> [SimulationEvent] {
        defer { pendingEvents.removeAll(keepingCapacity: true) }
        return pendingEvents
    }

    // MARK: Detectors (§4.5)

    /// Attaches (or detaches, with nil) the detector layer. Attaching
    /// rebaselines from the current track plane, so mid-run attachment is
    /// sound; the pose ring and growth series start fresh from this step.
    public func attachDetectors(_ options: DetectorOptions?) {
        guard let options else {
            detectors = nil
            return
        }
        let suite = DetectorSuite(options: options, simulator: self)
        detectors = suite
        suite.rebaseline()
    }

    public var detectorsAttached: Bool { detectors != nil }

    /// Detector state snapshot; nil when no detectors are attached.
    public var detectorReadout: DetectorReadout? { detectors?.readout }

    /// The §4.5 growth series recorded so far (empty without detectors).
    public var growthSeries: [GrowthSample] { detectors?.growthSeries ?? [] }

    /// Applies authoring edits to the current grid (§6.2 pencil draw). Cells
    /// are written directly — symbol counts and dirty tracking update, the
    /// track plane does not (drawn cells are not visits), and no undo-ring
    /// record is made (drawing is an authoring action, QUESTIONS.md Q15; the
    /// Lab only draws at step 0). Out-of-range symbols throw.
    public func editCells(_ edits: [(cell: CellCoord, symbol: UInt8)]) throws {
        for (cell, symbol) in edits {
            guard Int(symbol) < rule.symbolCount else {
                throw SimulatorError.cellSymbolOutOfRange(cell)
            }
        }
        generation &+= 1
        let grid = anyGrid
        for (cell, symbol) in edits {
            let p = topology.wrap(cell)
            let old = grid.writeSymbol(symbol, p.x, p.y, generation: generation)
            if old != symbol {
                if old != 0 { symbolCounts[Int(old)] -= 1 }
                if symbol != 0 { symbolCounts[Int(symbol)] += 1 }
            }
        }
        detectors?.noteBulkMutation()
    }

    /// Track-plane readers for the detector layer and measures.
    @inline(__always)
    func isTracked(_ x: Int32, _ y: Int32) -> Bool {
        switch storage {
        case .sparse(let g): g.isTracked(x, y)
        case .torus(let g): g.isTracked(x, y)
        }
    }

    @inline(__always)
    func readSymbolRaw(_ x: Int32, _ y: Int32) -> UInt8 {
        switch storage {
        case .sparse(let g): g.readSymbol(x, y)
        case .torus(let g): g.readSymbol(x, y)
        }
    }

    /// Visits every tracked cell until `body` returns false; returns false
    /// on early exit.
    @discardableResult
    func forEachTrackedCell(_ body: (Int32, Int32) -> Bool) -> Bool {
        switch storage {
        case .sparse(let g): g.forEachTrackedCell(body)
        case .torus(let g): g.forEachTrackedCell(body)
        }
    }

    /// All non-blank cells sorted by (y, then x) — the canonical order used
    /// by the digest (QUESTIONS.md Q3) and exports.
    public func nonBlankCellsSorted() -> [(cell: CellCoord, symbol: UInt8)] {
        let cells: [(CellCoord, UInt8)]
        switch storage {
        case .sparse(let g): cells = g.nonBlankCells()
        case .torus(let g): cells = g.nonBlankCells()
        }
        return cells
            .map { (cell: $0.0, symbol: $0.1) }
            .sorted { ($0.cell.y, $0.cell.x) < ($1.cell.y, $1.cell.x) }
    }

    /// FNV-1a 64 digest of the canonical state stream (QUESTIONS.md Q3):
    /// step count, live heads in id order, then non-blank cells sorted by
    /// (y, x). The track plane is excluded (Q2).
    public func digest() -> UInt64 {
        var hash = FNV1a()
        hash.mix(stepCount)
        hash.mix(UInt32(heads.count))
        for head in heads {
            hash.mix(head.id)
            hash.mix(UInt32(bitPattern: head.position.x))
            hash.mix(UInt32(bitPattern: head.position.y))
            hash.mix(head.direction.rawValue)
            hash.mix(head.state)
        }
        // Streamed in (y, x) order without a cell list (review F017: three
        // per-cell arrays on the actor, O(n log n)): the same byte stream
        // the sorted list produced, so Q3's digest and the §11.3 goldens
        // are unmoved — the landmark goldens hard-assert it.
        forEachNonBlankCellSorted { x, y, symbol in
            hash.mix(UInt32(bitPattern: x))
            hash.mix(UInt32(bitPattern: y))
            hash.mix(symbol)
        }
        return hash.value
    }

    /// Visits every non-blank cell in (y, x) ascending order — the digest's
    /// canonical order (Q3) — without materialising a list. Sparse grid:
    /// 64-row bands in ty order; within a band, row by row across the
    /// band's tiles in tx order, column by column — the global (y, x)
    /// sequence exactly. Torus: the flat buffer's index order IS (y, x)
    /// order. O(tiles) memory.
    func forEachNonBlankCellSorted(_ body: (Int32, Int32, UInt8) -> Void) {
        switch storage {
        case .sparse(let grid):
            var bands: [Int32: [(tx: Int32, tile: Tile)]] = [:]
            for (coord, tile) in grid.tiles {
                bands[coord.ty, default: []].append((coord.tx, tile))
            }
            for ty in bands.keys.sorted() {
                let band = bands[ty]!.sorted { $0.tx < $1.tx }
                let baseY = ty << Tile.shift
                var row = 0
                while row < 64 {
                    let y = baseY + Int32(row)
                    let rowBase = row << Tile.shift
                    for (tx, tile) in band {
                        let baseX = tx << Tile.shift
                        var column = 0
                        while column < 64 {
                            let symbol = tile.symbols[rowBase | column]
                            if symbol != 0 { body(baseX + Int32(column), y, symbol) }
                            column += 1
                        }
                    }
                    row += 1
                }
            }
        case .torus(let grid):
            grid.forEachNonBlankCell(body)
        }
    }

    // MARK: Stepping

    /// Executes up to `n` steps; returns how many ran (fewer only if the
    /// simulation died or `stopOnFirstEvent` fired). Chooses the fast or
    /// general path per batch (§4.3).
    ///
    /// `stopOnFirstEvent` returns at the exact step that appended a new
    /// engine or detector event — §6.3's "Run to next event" lands on the
    /// event's step, not somewhere later in a batch.
    @discardableResult
    public func step(_ n: Int, stopOnFirstEvent: Bool = false) -> Int {
        guard n > 0 else { return 0 }
        generation &+= 1
        let eventBase = pendingEvents.count
        var executed = 0
        while executed < n, !heads.isEmpty {
            if heads.count == 1, !forceGeneralPath {
                executed += fastRun(
                    limit: n - executed, stopOnEvents: stopOnFirstEvent,
                    eventBase: eventBase)
            } else {
                generalStepDispatch()
                executed += 1
            }
            if stopOnFirstEvent, pendingEvents.count > eventBase { break }
        }
        if trailAgesEnabled { sweepTrailAges(executed: executed) }
        return executed
    }

    private func fastRun(limit: Int, stopOnEvents: Bool, eventBase: Int) -> Int {
        let outcome: (executed: Int, needsGeneral: Bool)
        switch storage {
        case .sparse(let g):
            outcome = fastBatch(g, limit: limit, stopOnEvents: stopOnEvents, eventBase: eventBase)
        case .torus(let g):
            outcome = fastBatch(g, limit: limit, stopOnEvents: stopOnEvents, eventBase: eventBase)
        }
        if outcome.needsGeneral, outcome.executed < limit {
            // A spawn entry needs the general step's full phase machinery.
            generalStepDispatch()
            return outcome.executed + 1
        }
        return outcome.executed
    }

    private func generalStepDispatch() {
        switch storage {
        case .sparse(let g): generalStep(g)
        case .torus(let g): generalStep(g)
        }
    }

    /// QUESTIONS.md Q25: true when a head at (x, y) heading `direction` has
    /// no representable cell to move to. Torus coordinates stay far inside
    /// ±2³¹ (w·h ≤ 2²⁸), so on a torus this is simply always false.
    @inline(__always)
    static func leavesGrid(_ x: Int32, _ y: Int32, _ direction: UInt8) -> Bool {
        switch direction {
        case 0: y == Int32.max
        case 1: x == Int32.max
        case 2: y == Int32.min
        default: x == Int32.min
        }
    }

    @inline(__always)
    func wrapMoved(_ x: inout Int32, _ y: inout Int32) {
        if torusWidth > 0 {
            if x < 0 { x = torusWidth - 1 } else if x >= torusWidth { x = 0 }
            if y < 0 { y = torusHeight - 1 } else if y >= torusHeight { y = 0 }
        }
    }

    /// Halts at the representable edge so far (QUESTIONS.md Q25); the
    /// controller pauses a run when it rises.
    public private(set) var boundaryHaltCount = 0

    /// A boundary halt in an algebraic run ends reversibility: the inverse
    /// step assumes the head moved, and the head is gone. The run gives up
    /// step-back politely (§4.4's refusal) rather than computing nonsense —
    /// the same consequence a pencil edit has.
    private func noteBoundaryHalt() {
        boundaryHaltCount += 1
        if undoRing == nil { recordingDisabled = true }
    }

    /// The single-head fast path: the classic loop of Dewdney 1989, batched.
    /// Stops early on halt/undefined (consuming that step), on a spawn
    /// entry (not consumed — the general path runs it), or on a fresh event
    /// when `stopOnEvents` is set.
    private func fastBatch<G: SimGrid>(
        _ grid: G, limit: Int, stopOnEvents: Bool, eventBase: Int
    ) -> (Int, needsGeneral: Bool) {
        var head = heads[0]
        var x = head.position.x
        var y = head.position.y
        var direction = head.direction.rawValue
        var state = head.state
        let symbolCount = compiled.symbolCount
        var stateBase = (Int(state) - 1) * symbolCount
        let gen = generation
        let stepBase = stepCount

        var executed = 0
        var visited = distinctCellsVisited
        var bbox = trackBoundingBox ?? CellRect(cell: head.position)
        var counts = symbolCounts
        var needsGeneral = false
        var halted: HaltCause?
        let recording = undoRing != nil
        let det = detectors
        let trailOn = trailAgesEnabled
        let epoch = trailEpoch

        compiled.entries.withUnsafeBufferPointer { table in
            while executed < limit {
                let symbol = grid.readSymbol(x, y)
                let entry = table[stateBase + Int(symbol)]

                if entry & CompiledRule.specialMask != 0 {
                    if entry & CompiledRule.spawnBit != 0 {
                        needsGeneral = true
                        break
                    }
                    // Halt or undefined: the step happens — no write, no move.
                    executed += 1
                    halted =
                        entry & CompiledRule.haltBit != 0 ? .haltAction : .undefinedEntry
                    if recording {
                        let record = GeneralStepRecord()
                        record.haltedHeads = [
                            Head(
                                id: head.id, position: CellCoord(x: x, y: y),
                                direction: Direction(rawValue: direction)!, state: state)
                        ]
                        record.capAnnouncedBefore = capAnnounced
                        record.measure()
                        undoRing!.append(.general(record))
                    }
                    break
                }

                // Q25: the move this entry calls for would leave the
                // representable grid — the head halts here, before writing,
                // exactly as an `H` entry would. Never a silent wrap.
                let nextDirection = (direction &+ UInt8(entry & 3)) & 3
                if Self.leavesGrid(x, y, nextDirection) {
                    executed += 1
                    halted = .coordinateLimit
                    if recording {
                        let record = GeneralStepRecord()
                        record.haltedHeads = [
                            Head(
                                id: head.id, position: CellCoord(x: x, y: y),
                                direction: Direction(rawValue: direction)!, state: state)
                        ]
                        record.capAnnouncedBefore = capAnnounced
                        record.measure()
                        undoRing!.append(.general(record))
                    }
                    break
                }

                executed += 1
                let write = CompiledRule.writeSymbol(entry)
                let previousDirection = direction
                let previousState = state
                let writeCellX = x
                let writeCellY = y
                var wrote = false
                if write != symbol {
                    _ = grid.writeSymbol(write, x, y, generation: gen)
                    if symbol != 0 { counts[Int(symbol)] -= 1 }
                    if write != 0 { counts[Int(write)] += 1 }
                    wrote = true
                }
                direction = nextDirection
                switch direction {
                case 0: y &+= 1
                case 1: x &+= 1
                case 2: y &-= 1
                default: x &-= 1
                }
                wrapMoved(&x, &y)
                let marked = grid.markTrack(x, y, generation: gen)
                if marked {
                    visited += 1
                    if x < bbox.minX { bbox.minX = x }
                    if x > bbox.maxX { bbox.maxX = x }
                    if y < bbox.minY { bbox.minY = y }
                    if y > bbox.maxY { bbox.maxY = y }
                }
                if trailOn {
                    grid.recordAge(
                        x, y,
                        stored: UInt32(truncatingIfNeeded: stepBase &+ UInt64(executed)) &+ 1,
                        generation: gen, epoch: epoch)
                }
                let next = CompiledRule.nextState(entry)
                if next != state {
                    state = next
                    stateBase = (Int(state) - 1) * symbolCount
                }
                if recording {
                    undoRing!.append(
                        .fast(
                            UndoRing.packFast(
                                previousDirection: previousDirection,
                                previousState: previousState,
                                oldSymbol: symbol, wrote: wrote, newlyMarked: marked)))
                }
                if let det {
                    let step = stepBase &+ UInt64(executed)
                    det.recordFastStep(
                        step: step, x: x, y: y, direction: direction, state: state,
                        newlyVisited: marked, wrote: wrote,
                        writeX: writeCellX, writeY: writeCellY,
                        minX: bbox.minX, minY: bbox.minY, maxX: bbox.maxX, maxY: bbox.maxY,
                        visited: visited)
                    if step >= det.nextGrowthStep, det.options.growth {
                        det.recordGrowthSampleFast(
                            step: step, x: x, y: y, state: state,
                            minX: bbox.minX, minY: bbox.minY,
                            maxX: bbox.maxX, maxY: bbox.maxY, visited: visited)
                    }
                    if stopOnEvents, pendingEvents.count > eventBase { break }
                }
            }
        }

        stepCount &+= UInt64(executed)
        distinctCellsVisited = visited
        trackBoundingBox = bbox
        symbolCounts = counts

        if let cause = halted {
            haltedHeadCount += 1
            if cause == .coordinateLimit { noteBoundaryHalt() }
            pendingEvents.append(.headHalted(id: head.id, step: stepCount, cause: cause))
            heads.removeAll()
            capAnnounced = false
            pendingEvents.append(.simulationDied(step: stepCount))
            // The dead head's ring retires with a broken event, as the
            // general path's realignment does for every removed head — and
            // in the same order, after the death (review F019: the readout
            // kept a live highway on a dead world).
            det?.recordHalt(step: stepCount)
        } else {
            head.position = CellCoord(x: x, y: y)
            head.direction = Direction(rawValue: direction)!
            head.state = state
            heads[0] = head
        }
        return (executed, needsGeneral)
    }

    /// The general multi-head path — a phase-faithful §2.1 step over reused
    /// scratch buffers.
    private func generalStep<G: SimGrid>(_ grid: G) {
        stepCount &+= 1
        let gen = generation
        let count = heads.count
        let symbolCount = compiled.symbolCount

        if scratchEntries.count < count {
            scratchEntries.append(
                contentsOf: [UInt64](repeating: 0, count: count - scratchEntries.count))
            scratchStartX.append(
                contentsOf: [Int32](repeating: 0, count: count - scratchStartX.count))
            scratchStartY.append(
                contentsOf: [Int32](repeating: 0, count: count - scratchStartY.count))
            scratchStartDir.append(
                contentsOf: [UInt8](repeating: 0, count: count - scratchStartDir.count))
            scratchReadSymbol.append(
                contentsOf: [UInt8](repeating: 0, count: count - scratchReadSymbol.count))
        }

        // Phase 1 (read): every head, in creation order, against the
        // start-of-step grid.
        for i in 0..<count {
            let head = heads[i]
            let symbol = grid.readSymbol(head.position.x, head.position.y)
            scratchEntries[i] = compiled.entry(
                stateBase: (Int(head.state) - 1) * symbolCount, symbol: symbol)
            scratchStartX[i] = head.position.x
            scratchStartY[i] = head.position.y
            scratchStartDir[i] = head.direction.rawValue
            scratchReadSymbol[i] = symbol
        }

        let record = undoRing != nil ? GeneralStepRecord() : nil
        record?.capAnnouncedBefore = capAnnounced

        // Phase 2.1 — halts (H and undefined): removed, no write, no move.
        // A head whose move would leave the representable grid halts the
        // same way (QUESTIONS.md Q25) — decided here, before the writes, so
        // it proposes no change and does not vote (Q21).
        var survivorIndices: [Int] = []
        survivorIndices.reserveCapacity(count)
        for i in 0..<count {
            let entry = scratchEntries[i]
            if entry & (CompiledRule.haltBit | CompiledRule.undefinedBit) != 0 {
                haltedHeadCount += 1
                let cause: HaltCause =
                    entry & CompiledRule.haltBit != 0 ? .haltAction : .undefinedEntry
                pendingEvents.append(
                    .headHalted(id: heads[i].id, step: stepCount, cause: cause))
                record?.haltedHeads.append(heads[i])
            } else if Self.leavesGrid(
                scratchStartX[i], scratchStartY[i],
                (scratchStartDir[i] &+ CompiledRule.turnDelta(entry)) & 3)
            {
                haltedHeadCount += 1
                noteBoundaryHalt()
                pendingEvents.append(
                    .headHalted(id: heads[i].id, step: stepCount, cause: .coordinateLimit))
                record?.haltedHeads.append(heads[i])
            } else {
                survivorIndices.append(i)
            }
        }

        // Phase 2.2 — writes under the agreement rule. A head that rewrites
        // the symbol it read proposes no change and does not vote
        // (QUESTIONS.md Q21): Turk's prose rule (c) is agreement on the
        // *change*, and his prime sieve — §2.1's own arbiter — depends on
        // it (a row-walker's no-op `a` must not veto a column-marker's `b`;
        // with this reading the sieve never has a genuine disagreement and
        // matches Turk's sequential code cell for cell).
        writeIntents.removeAll(keepingCapacity: true)
        for i in survivorIndices {
            let write = UInt16(CompiledRule.writeSymbol(scratchEntries[i]))
            if write == UInt16(scratchReadSymbol[i]) { continue }
            let cell = CellCoord(x: scratchStartX[i], y: scratchStartY[i])
            if let existing = writeIntents[cell] {
                if existing != write { writeIntents[cell] = existing | Self.conflictFlag }
            } else {
                writeIntents[cell] = write
            }
        }
        for (cell, intent) in writeIntents where intent & Self.conflictFlag == 0 {
            let symbol = UInt8(intent)
            let old = grid.writeSymbol(symbol, cell.x, cell.y, generation: gen)
            if old != symbol {
                if old != 0 { symbolCounts[Int(old)] -= 1 }
                if symbol != 0 { symbolCounts[Int(symbol)] += 1 }
                detectors?.noteSymbolMutation(cell.x, cell.y)
            }
            record?.writes.append((cell: cell, oldSymbol: old))
        }

        // Phases 2.3–2.5 — move, state, spawn (§2.1's pinned order; spawn
        // timing provisional per §2.1's note, QUESTIONS.md Q6).
        var newHeads: [Head] = []
        newHeads.reserveCapacity(survivorIndices.count)
        var spawned: [Head] = []

        for i in survivorIndices {
            let entry = scratchEntries[i]
            var head = heads[i]
            let startDirection = scratchStartDir[i]

            let direction = (startDirection &+ CompiledRule.turnDelta(entry)) & 3
            var x = scratchStartX[i]
            var y = scratchStartY[i]
            switch direction {
            case 0: y &+= 1
            case 1: x &+= 1
            case 2: y &-= 1
            default: x &-= 1
            }
            wrapMoved(&x, &y)
            head.position = CellCoord(x: x, y: y)
            head.direction = Direction(rawValue: direction)!
            head.state = CompiledRule.nextState(entry)
            newHeads.append(head)
            record?.survivorPrev.append((direction: startDirection, state: heads[i].state))
            if noteVisit(x, y, grid: grid) {
                record?.trackMarks.append(CellCoord(x: x, y: y))
            }
            if trailAgesEnabled {
                grid.recordAge(
                    x, y, stored: UInt32(truncatingIfNeeded: stepCount) &+ 1, generation: gen,
                    epoch: trailEpoch)
            }

            if entry & CompiledRule.spawnBit != 0 {
                if nextHeadID == .max {
                    // The id space is spent (review F311): suppress like the
                    // cap, announce once, let the controller pause once.
                    if !idExhaustionAnnounced {
                        idExhaustionAnnounced = true
                        headCapEpisodeCount += 1
                        pendingEvents.append(.headIDsExhausted(step: stepCount))
                    }
                } else if survivorIndices.count + spawned.count < headCap {
                    let child = Head(
                        id: nextHeadID,
                        position: CellCoord(x: scratchStartX[i], y: scratchStartY[i]),
                        direction: Direction(
                            rawValue: (startDirection &+ CompiledRule.spawnTurnDelta(entry)) & 3)!,
                        state: CompiledRule.spawnState(entry))
                    nextHeadID += 1
                    spawnedHeadCount += 1
                    spawned.append(child)
                    capAnnounced = false  // a successful spawn ends a cap episode
                    if noteVisit(child.position.x, child.position.y, grid: grid) {
                        record?.trackMarks.append(child.position)
                    }
                    if trailAgesEnabled {
                        grid.recordAge(
                            child.position.x, child.position.y,
                            stored: UInt32(truncatingIfNeeded: stepCount) &+ 1,
                            generation: gen, epoch: trailEpoch)
                    }
                } else if !capAnnounced {
                    // One event per cap episode (Q8 as amended, F001): the
                    // per-step emission flooded the log and made
                    // run-to-event stop every step at the cap.
                    capAnnounced = true
                    headCapEpisodeCount += 1
                    pendingEvents.append(.headCapReached(step: stepCount, cap: headCap))
                }
            }
        }

        heads = newHeads + spawned
        if heads.count < headCap { capAnnounced = false }
        if heads.isEmpty {
            pendingEvents.append(.simulationDied(step: stepCount))
        }
        if let record {
            record.spawnedCount = spawned.count
            record.measure()
            undoRing!.append(.general(record))
        }
        detectors?.recordGeneralStep(step: stepCount)
    }
}

/// FNV-1a, 64-bit.
struct FNV1a {
    private(set) var value: UInt64 = 0xCBF2_9CE4_8422_2325
    private static let prime: UInt64 = 0x0000_0100_0000_01B3

    @inline(__always)
    mutating func mix(_ byte: UInt8) {
        value = (value ^ UInt64(byte)) &* Self.prime
    }

    mutating func mix(_ v: UInt32) {
        withUnsafeBytes(of: v.littleEndian) { for b in $0 { mix(b) } }
    }

    mutating func mix(_ v: UInt64) {
        withUnsafeBytes(of: v.littleEndian) { for b in $0 { mix(b) } }
    }
}
