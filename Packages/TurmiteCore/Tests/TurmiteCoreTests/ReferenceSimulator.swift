import TurmiteCore

/// The naïve reference stepper — SPEC.md §11.1's keystone.
///
/// This is the executable form of §2.1's two-phase step, implemented as
/// literally as possible: a dictionary grid, straight-line phases, no
/// optimisation of any kind. The optimised engine is judged against it.
///
/// Every semantic pin lives here in spec order:
///  * Phase 1 (read): every live head, in creation order, looks up its entry
///    against the start-of-step grid.
///  * Phase 2 (commit):
///    1. Halt: heads whose action is H — or whose entry is undefined — are
///       removed. No write, no move.
///    2. Writes: a cell changes only if all heads writing it agree on the new
///       symbol (Turk 2025 §4.3, conflict rule c).
///    3. Moves: d ← (d + t) mod 4, then one cell in the new direction.
///    4. States: survivors adopt s_new.
///    5. Spawns: new head at the parent's PRE-MOVE cell, direction = parent's
///       START-OF-STEP direction rotated by t, appended in parent order; it
///       takes its first full step next time step. PROVISIONAL per §2.1's own
///       note — the M6 prime-sieve test (§11.8) is the arbiter
///       (QUESTIONS.md Q6).
struct ReferenceSimulator {
    let rule: MachineRule
    let topology: Topology
    /// Live-head cap (SPEC.md §7 spawn cap): a spawn that would push the live
    /// count past the cap is suppressed, with one headCapReached event per
    /// cap EPISODE — the first suppressed spawn announces it; a successful
    /// spawn or a drop below the cap re-arms it (QUESTIONS.md Q8 as amended
    /// by the fix phase, review F001).
    let headCap: Int

    /// Only non-blank symbols are stored; a missing key is blank (0).
    private(set) var grid: [CellCoord: UInt8] = [:]
    /// Live heads, always in creation (id) order.
    private(set) var heads: [Head] = []
    /// Every cell a head has ever occupied (GPST's "track").
    private(set) var track: Set<CellCoord> = []
    private(set) var stepCount: UInt64 = 0
    private(set) var haltedHeadCount = 0
    private(set) var spawnedHeadCount = 0
    private(set) var events: [SimulationEvent] = []
    private var nextHeadID: UInt32 = 0
    /// Head-cap episode latch (Q8 as amended by the fix phase, F001).
    private var capAnnounced = false

    init(
        rule: MachineRule,
        heads initialHeads: [Head] = [.initial],
        cells: [CellCoord: UInt8] = [:],
        topology: Topology = .infinite,
        headCap: Int = 1 << 20
    ) {
        precondition(topology.isValid)
        self.rule = rule
        self.topology = topology
        self.headCap = headCap
        // Pattern reading order (rows from the top, left to right): on a
        // torus the cell read later wins a collision — the engine's pinned
        // order (review F006).
        let ordered = cells.sorted { a, b in
            a.key.y != b.key.y ? a.key.y > b.key.y : a.key.x < b.key.x
        }
        for (cell, symbol) in ordered where symbol != 0 {
            precondition(Int(symbol) < rule.symbolCount, "initial cell symbol out of range")
            grid[topology.wrap(cell)] = symbol
        }
        for (i, head) in initialHeads.enumerated() {
            precondition(head.state >= 1 && Int(head.state) <= rule.stateCount)
            var h = head
            h.id = UInt32(i)
            h.position = topology.wrap(h.position)
            heads.append(h)
            track.insert(h.position)
        }
        nextHeadID = UInt32(initialHeads.count)
    }

    func symbol(at p: CellCoord) -> UInt8 {
        grid[topology.wrap(p)] ?? 0
    }

    mutating func step(_ n: Int = 1) {
        for _ in 0..<n {
            // "The simulation halts when no live heads remain."
            guard !heads.isEmpty else { return }
            stepOnce()
        }
    }

    private mutating func stepOnce() {
        stepCount += 1

        // Phase 1 (read): all lookups against the start-of-step grid.
        let lookups = heads.map { rule.entry(state: $0.state, symbol: symbol(at: $0.position)) }

        // Phase 2.1 — halts (H and undefined): removed, no write, no move.
        var survivors: [(head: Head, entry: RuleEntry)] = []
        for (head, entry) in zip(heads, lookups) {
            switch entry.action {
            case .halt:
                haltedHeadCount += 1
                events.append(.headHalted(id: head.id, step: stepCount, cause: .haltAction))
            case .undefined:
                haltedHeadCount += 1
                events.append(.headHalted(id: head.id, step: stepCount, cause: .undefinedEntry))
            case .turn(let t):
                // Q25: a move that would leave the representable grid halts
                // the head here, before writing, exactly as `H` would.
                if case .infinite = topology,
                    head.position.movedChecked(head.direction.turned(t)) == nil
                {
                    haltedHeadCount += 1
                    events.append(
                        .headHalted(id: head.id, step: stepCount, cause: .coordinateLimit))
                } else {
                    survivors.append((head, entry))
                }
            }
        }

        // Phase 2.2 — writes with the agreement rule: the symbol changes only
        // if all heads writing the cell agree on the new symbol. A head
        // that rewrites the symbol it read proposes no change and does not
        // vote (QUESTIONS.md Q21 — the prime sieve's requirement).
        enum Intent { case agreed(UInt8), conflict }
        var intents: [CellCoord: Intent] = [:]
        for (head, entry) in survivors {
            if entry.writeSymbol == (grid[head.position] ?? 0) { continue }
            switch intents[head.position] {
            case nil:
                intents[head.position] = .agreed(entry.writeSymbol)
            case .agreed(let s) where s != entry.writeSymbol:
                intents[head.position] = .conflict
            default:
                break
            }
        }
        for (cell, intent) in intents {
            if case .agreed(let s) = intent {
                if s == 0 { grid.removeValue(forKey: cell) } else { grid[cell] = s }
            }
        }

        // Phases 2.3–2.5 need each survivor's start-of-step pose.
        var moved: [Head] = []
        var spawned: [Head] = []
        for (head, entry) in survivors {
            guard case .turn(let t) = entry.action else { fatalError("unreachable") }
            let startDirection = head.direction
            let preMoveCell = head.position

            // Phase 2.3 — turn, then move one cell in the new direction.
            var h = head
            h.direction = startDirection.turned(t)
            h.position = topology.wrap(preMoveCell.moved(h.direction))
            track.insert(h.position)

            // Phase 2.4 — adopt the new state.
            h.state = entry.nextState
            moved.append(h)

            // Phase 2.5 — spawn at the pre-move cell, direction relative to
            // the start-of-step direction, appended in parent order.
            if let spawn = entry.spawn {
                // Cap check: live heads after halts plus spawns so far this step.
                if survivors.count + spawned.count < headCap {
                    let newHead = Head(
                        id: nextHeadID,
                        position: preMoveCell,
                        direction: startDirection.turned(spawn.turn),
                        state: spawn.state)
                    nextHeadID += 1
                    spawnedHeadCount += 1
                    spawned.append(newHead)
                    track.insert(newHead.position)
                    capAnnounced = false
                } else if !capAnnounced {
                    // One event per cap episode (Q8 as amended, F001).
                    capAnnounced = true
                    events.append(.headCapReached(step: stepCount, cap: headCap))
                }
            }
        }

        heads = moved + spawned
        if heads.count < headCap { capAnnounced = false }
        if heads.isEmpty {
            events.append(.simulationDied(step: stepCount))
        }
    }

    /// Naively recomputed statistics, for cross-checking the engine's
    /// incremental ones (§11.1: "grid, heads, stats").
    var currentStats: SimulationStats {
        var stats = SimulationStats()
        stats.stepCount = stepCount
        stats.liveHeadCount = heads.count
        stats.haltedHeadCount = haltedHeadCount
        stats.spawnedHeadCount = spawnedHeadCount
        stats.distinctCellsVisited = track.count
        var counts = [Int](repeating: 0, count: rule.symbolCount)
        for symbol in grid.values { counts[Int(symbol)] += 1 }
        stats.nonBlankCellCounts = counts
        var bbox: CellRect?
        for cell in track {
            if bbox == nil { bbox = CellRect(cell: cell) } else { bbox!.formUnion(cell) }
        }
        stats.trackBoundingBox = bbox
        return stats
    }
}
