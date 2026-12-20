// Time reversal — SPEC.md §4.4.
//
// Algebraic inverse: available iff the rule is reversible AND the run is
// single-head (from (s′, c′) recover the entry, un-move, un-turn, restore the
// symbol). All {L,R} rule-string vants qualify. Everything else — multi-head
// starts, H/undefined/spawn tables, non-bijective write maps — records into
// the undo ring instead; step-back beyond the ring politely refuses.
//
// The track plane and its monotone stats under reversal follow QUESTIONS.md
// Q2: the ring path restores track bits and the visited count exactly; the
// algebraic path cannot (information-theoretic), so they remain high-water
// marks there. The bounding box is high-water under both paths. The
// round-trip contract is on the digest: grid symbols + heads + step count.

/// Why a `stepBack` stopped early.
public enum StepBackStop: Hashable, Sendable {
    /// Step 0 reached — there is no earlier configuration.
    case atStepZero
    /// The undo ring no longer holds older steps (§4.4: "politely refuses").
    case historyExhausted
    /// The controller's transport was busy — running, or a headless
    /// operation in flight — so nothing was rewound: the transport refuses
    /// rather than interleaves (review fix phase, Batch 1).
    case transportBusy
}

/// Inverse lookup for algebraic reversal: (post-state, written symbol) →
/// (pre-state, pre-symbol, turn). Total exactly when the rule's
/// (s, c) ↦ (s′, c′) map is a bijection on S × Q.
struct InverseRule {
    /// index = (postState − 1) * K + writtenSymbol;
    /// packed: prevState | prevSymbol << 8 | turnDelta << 16.
    let entries: [UInt32]

    init?(_ rule: MachineRule) {
        guard rule.isReversible else { return nil }
        var table = [UInt32](repeating: .max, count: rule.stateCount * rule.symbolCount)
        for state in 1...rule.stateCount {
            for symbol in 0..<rule.symbolCount {
                let entry = rule.entry(state: UInt8(state), symbol: UInt8(symbol))
                guard case .turn(let turn) = entry.action else { return nil }
                let index = (Int(entry.nextState) - 1) * rule.symbolCount + Int(entry.writeSymbol)
                table[index] =
                    UInt32(state) | UInt32(symbol) << 8 | UInt32(turn.rawValue) << 16
            }
        }
        entries = table
    }
}

extension Simulator {
    /// True when this run steps back algebraically (reversible rule,
    /// single-head start) — unlimited history at forward speed.
    public var usesAlgebraicReversal: Bool { undoRing == nil && !recordingDisabled }

    /// How many steps back are possible right now.
    public var stepBackAvailable: Int {
        if recordingDisabled { return 0 }
        if let ring = undoRing { return min(ring.stepsHeld, Int(clamping: stepCount)) }
        return Int(clamping: stepCount)
    }

    /// Steps backwards up to `n` steps. Returns how many executed and why it
    /// stopped early (nil when the full request ran).
    @discardableResult
    public func stepBack(_ n: Int) -> (executed: Int, stoppedBy: StepBackStop?) {
        guard n > 0 else { return (0, nil) }
        if recordingDisabled { return (0, .historyExhausted) }
        generation &+= 1
        let outcome: (Int, StepBackStop?)
        if undoRing == nil {
            let inverse = InverseRule(rule)!
            switch storage {
            case .sparse(let grid): outcome = algebraicBack(grid, inverse, n)
            case .torus(let grid): outcome = algebraicBack(grid, inverse, n)
            }
        } else {
            switch storage {
            case .sparse(let grid): outcome = ringBack(grid, n)
            case .torus(let grid): outcome = ringBack(grid, n)
            }
        }
        if outcome.0 > 0 {
            // Undelivered events from undone steps never happened.
            pendingEvents.removeAll { eventStep($0) > stepCount }
            // The ring path restored the track plane exactly: the bounding
            // box follows it, recomputed on the next read — once per call,
            // never per step (Q2 as amended; review F036: the high-water box
            // stayed the symmetry detector's mirror centre after a rewind).
            if undoRing != nil { trackBoundingBoxStale = true }
            detectors?.rewind(toStep: stepCount)
            // Trail ages cannot be rewound (the previous visit time of a
            // cell is gone); a cleared plane restarts honestly (§5.2).
            clearTrailAges()
        }
        return outcome
    }

    private func eventStep(_ event: SimulationEvent) -> UInt64 {
        switch event {
        case .headHalted(_, let step, _): step
        case .simulationDied(let step): step
        case .headCapReached(let step, _): step
        case .headIDsExhausted(let step): step
        case .memorySoftLimit(let step, _, _): step
        case .memoryHardLimit(let step, _, _): step
        case .highwayDetected(let step, _, _, _): step
        case .highwayBroken(let step, _, _): step
        case .boundedCycleDetected(let step, _, _): step
        case .boundedCycleBroken(let step, _, _): step
        case .symmetryDetected(let step, _): step
        }
    }

    // MARK: Algebraic path

    private func algebraicBack<G: SimGrid>(
        _ grid: G, _ inverse: InverseRule, _ n: Int
    ) -> (Int, StepBackStop?) {
        // A restored dead-world checkpoint of a reversible rule keeps the
        // algebraic mode with no heads — refuse politely, don't trap.
        guard !heads.isEmpty else { return (0, .atStepZero) }
        var head = heads[0]
        var x = head.position.x
        var y = head.position.y
        var direction = head.direction.rawValue
        var state = head.state
        let symbolCount = compiled.symbolCount
        let gen = generation
        var counts = symbolCounts
        var remainingSteps = stepCount
        var executed = 0
        var stop: StepBackStop?

        inverse.entries.withUnsafeBufferPointer { table in
            while executed < n {
                guard remainingSteps > 0 else {
                    stop = .atStepZero
                    break
                }
                // Un-move: the written cell is one step behind the current
                // direction.
                switch direction {
                case 0: y &-= 1
                case 1: x &-= 1
                case 2: y &+= 1
                default: x &+= 1
                }
                wrapMoved(&x, &y)
                let written = grid.readSymbol(x, y)
                let packed = table[(Int(state) - 1) * symbolCount + Int(written)]
                let previousSymbol = UInt8((packed >> 8) & 0xFF)
                if previousSymbol != written {
                    _ = grid.writeSymbol(previousSymbol, x, y, generation: gen)
                    if written != 0 { counts[Int(written)] -= 1 }
                    if previousSymbol != 0 { counts[Int(previousSymbol)] += 1 }
                }
                // Un-turn and restore the state.
                direction = (direction &+ 4 &- UInt8((packed >> 16) & 3)) & 3
                state = UInt8(packed & 0xFF)
                remainingSteps -= 1
                executed += 1
            }
        }

        head.position = CellCoord(x: x, y: y)
        head.direction = Direction(rawValue: direction)!
        head.state = state
        heads[0] = head
        stepCount = remainingSteps
        symbolCounts = counts
        return (executed, stop)
    }

    // MARK: Undo-ring path

    private func ringBack<G: SimGrid>(_ grid: G, _ n: Int) -> (Int, StepBackStop?) {
        var executed = 0
        while executed < n {
            guard stepCount > 0 else { return (executed, .atStepZero) }
            guard let record = undoRing!.popLast() else {
                return (executed, .historyExhausted)
            }
            switch record {
            case .fast(let packed): undoFastStep(packed, grid: grid)
            case .general(let general): undoGeneralStep(general, grid: grid)
            }
            stepCount -= 1
            executed += 1
        }
        return (executed, nil)
    }

    private func undoFastStep<G: SimGrid>(_ packed: UInt32, grid: G) {
        var head = heads[0]
        var x = head.position.x
        var y = head.position.y
        let gen = generation

        if packed & (1 << 19) != 0 {
            grid.unmarkTrack(x, y, generation: gen)
            distinctCellsVisited -= 1
            detectors?.noteUnvisit(x, y)
        }
        switch head.direction.rawValue {
        case 0: y &-= 1
        case 1: x &-= 1
        case 2: y &+= 1
        default: x &+= 1
        }
        wrapMoved(&x, &y)
        if packed & (1 << 18) != 0 {
            let oldSymbol = UInt8((packed >> 10) & 0xFF)
            let current = grid.writeSymbol(oldSymbol, x, y, generation: gen)
            if current != 0 { symbolCounts[Int(current)] -= 1 }
            if oldSymbol != 0 { symbolCounts[Int(oldSymbol)] += 1 }
        }
        head.position = CellCoord(x: x, y: y)
        head.direction = Direction(rawValue: UInt8(packed & 3))!
        head.state = UInt8((packed >> 2) & 0xFF)
        heads[0] = head
    }

    private func undoGeneralStep<G: SimGrid>(_ record: GeneralStepRecord, grid: G) {
        let gen = generation

        // Reverse of phase 2.5 — spawned heads sit at the tail.
        if record.spawnedCount > 0 {
            heads.removeLast(record.spawnedCount)
            nextHeadID -= UInt32(record.spawnedCount)
            if nextHeadID < .max { idExhaustionAnnounced = false }
            spawnedHeadCount -= record.spawnedCount
        }

        // Reverse of phases 2.3–2.4 — un-move and restore pose.
        for i in heads.indices {
            var head = heads[i]
            var x = head.position.x
            var y = head.position.y
            switch head.direction.rawValue {
            case 0: y &-= 1
            case 1: x &-= 1
            case 2: y &+= 1
            default: x &+= 1
            }
            wrapMoved(&x, &y)
            let previous = record.survivorPrev[i]
            head.position = CellCoord(x: x, y: y)
            head.direction = Direction(rawValue: previous.direction)!
            head.state = previous.state
            heads[i] = head
        }

        // Reverse of phase 2.2 — restore overwritten symbols.
        for (cell, oldSymbol) in record.writes {
            let current = grid.writeSymbol(oldSymbol, cell.x, cell.y, generation: gen)
            if current != oldSymbol {
                if current != 0 { symbolCounts[Int(current)] -= 1 }
                if oldSymbol != 0 { symbolCounts[Int(oldSymbol)] += 1 }
            }
        }

        // Track bits set this step are cleared (Q2: ring restores them).
        for cell in record.trackMarks {
            grid.unmarkTrack(cell.x, cell.y, generation: gen)
            distinctCellsVisited -= 1
            detectors?.noteUnvisit(cell.x, cell.y)
        }

        // Reverse of phase 2.1 — halted heads rejoin in id order.
        if !record.haltedHeads.isEmpty {
            haltedHeadCount -= record.haltedHeads.count
            heads = Self.mergeByID(heads, record.haltedHeads)
        }
        capAnnounced = record.capAnnouncedBefore
    }

    private static func mergeByID(_ a: [Head], _ b: [Head]) -> [Head] {
        var merged: [Head] = []
        merged.reserveCapacity(a.count + b.count)
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            if j == b.count || (i < a.count && a[i].id < b[j].id) {
                merged.append(a[i])
                i += 1
            } else {
                merged.append(b[j])
                j += 1
            }
        }
        return merged
    }
}
