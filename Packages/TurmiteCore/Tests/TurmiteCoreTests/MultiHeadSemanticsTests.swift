import Testing
import TurmiteCore

/// SPEC.md §11.11 — unit tests for the pinned multi-head semantics, asserted
/// as absolute outcomes on every implementation (reference and both engine
/// paths).
@Suite struct MultiHeadSemanticsTests {
    /// Two heads on one cell writing different symbols: the cell is left
    /// unchanged (Turk's agreement rule, §2.1 phase 2.2).
    @Test func disagreeingWritesLeaveCellUnchanged() throws {
        // state 1 writes b, state 2 writes c, everything turns R.
        let rule = try RuleTableCodec.parse("Rb1 Rb1 Rb1 / Rc2 Rc2 Rc2")
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(0, 0), direction: .south, state: 2),
        ]
        for var sim in TestImplementations.all(rule: rule, heads: heads) {
            sim.step(1)
            #expect(sim.symbol(at: cell(0, 0)) == 0, "conflicted write must not land")
            #expect(sim.liveHeads.count == 2)
            #expect(sim.liveHeads[0].position == cell(1, 0))  // N + R = E
            #expect(sim.liveHeads[1].position == cell(-1, 0))  // S + R = W
        }
    }

    /// A head that rewrites the symbol it read is not proposing a change, so
    /// it cannot veto a co-located head's change (QUESTIONS.md Q21 — Turk's
    /// prime sieve depends on this: a row-walker's no-op `a` over a
    /// column-marker's `b`).
    @Test func noOpRewriteDoesNotVetoAChange() throws {
        // state 1 writes b on a (a change); state 2 writes a on a (no-op).
        let rule = try RuleTableCodec.parse("Rb1 Rb1 Rb1 / Ra2 Ra2 Ra2")
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(0, 0), direction: .south, state: 2),
        ]
        for var sim in TestImplementations.all(rule: rule, heads: heads) {
            sim.step(1)
            #expect(sim.symbol(at: cell(0, 0)) == 1, "the only proposed change lands")
        }
        // Two no-op rewrites change nothing; a genuine b-vs-c disagreement
        // over a no-op third head still leaves the cell unchanged.
        let three = try RuleTableCodec.parse("Rb1 Rb1 Rb1 / Ra2 Ra2 Ra2 / Rc3 Rc3 Rc3")
        let trio = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(0, 0), direction: .south, state: 2),
            Head(id: 2, position: cell(0, 0), direction: .east, state: 3),
        ]
        for var sim in TestImplementations.all(rule: three, heads: trio) {
            sim.step(1)
            #expect(sim.symbol(at: cell(0, 0)) == 0, "b vs c disagree; the no-op does not break the tie")
        }
    }

    /// Two heads writing the same symbol agree, so the write happens.
    @Test func agreeingWritesLand() throws {
        let rule = try RuleTableCodec.parse("Rb1 Rb1 / Lb2 Lb2")
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(0, 0), direction: .north, state: 2),
        ]
        for var sim in TestImplementations.all(rule: rule, heads: heads) {
            sim.step(1)
            #expect(sim.symbol(at: cell(0, 0)) == 1, "agreed write must land")
        }
    }

    /// A halting head is removed before writes: it contributes no write
    /// intent, so a co-located writer proceeds unconflicted (§2.1 phase 2.1:
    /// "no write, no move").
    @Test func haltBeforeWrite() throws {
        let rule = try RuleTableCodec.parse("H H / Rb2 Rb2")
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
    }

    /// A head reaching an undefined entry halts with its own cause — "a
    /// signal, not a crash" (§2.1).
    @Test func undefinedEntryHaltsWithCause() throws {
        let rule = try RuleTableCodec.parse("Rb1 --")
        let engine = try Simulator(rule: rule)
        engine.step(10)
        // Step 1 writes b and returns…; step 5 revisits (0,0) which now
        // holds b → undefined → halt. (RL-like 4-cycle geometry: R turns
        // bring it home after 4 moves.)
        #expect(engine.isDead)
        let events = engine.drainEvents()
        #expect(
            events.contains { event in
                if case .headHalted(_, _, .undefinedEntry) = event { return true }
                return false
            })
        #expect(
            events.contains { event in
                if case .simulationDied = event { return true }
                return false
            })
    }

    /// Spawn semantics (§2.1 phase 2.5, provisional per Q6): child appears at
    /// the parent's pre-move cell, direction = parent's start-of-step
    /// direction rotated by t, and takes its first step the NEXT time step.
    @Test func spawnPlacementAndTiming() throws {
        let rule = try RuleTableCodec.parse("Rb1[L2] Rb1 / Fa2 Fb2")
        for var sim in TestImplementations.all(rule: rule) {
            sim.step(1)
            #expect(sim.liveHeads.count == 2)
            let parent = sim.liveHeads[0]
            let child = sim.liveHeads[1]
            #expect(parent.id == 0 && parent.position == cell(1, 0) && parent.direction == .east)
            #expect(child.id == 1, "spawned head continues the id sequence")
            #expect(child.position == cell(0, 0), "child at parent's pre-move cell")
            #expect(child.direction == .west, "start-of-step N rotated by L")
            #expect(child.state == 2)
            #expect(sim.currentStats.spawnedHeadCount == 1)

            // The child's first full step happens next tick: state 2 over
            // b(0,0) is Fb2 → forward (west) to (−1, 0).
            sim.step(1)
            #expect(sim.liveHeads.count == 3, "parent spawns again on blank a")
            #expect(sim.liveHeads[1].position == cell(-1, 0))
        }
    }

    /// Spawn ordering is deterministic: children are appended in parent
    /// order and ids continue the creation sequence.
    @Test func spawnOrderingDeterminism() throws {
        let rule = try RuleTableCodec.parse("Fb1[R1] Fa1[R1]")
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(5, 0), direction: .south, state: 1),
        ]
        for var sim in TestImplementations.all(rule: rule, heads: heads) {
            sim.step(1)
            #expect(sim.liveHeads.map(\.id) == [0, 1, 2, 3])
            #expect(sim.liveHeads[2].position == cell(0, 0), "head 0's child first")
            #expect(sim.liveHeads[2].direction == .east)  // N rotated R
            #expect(sim.liveHeads[3].position == cell(5, 0), "head 1's child second")
            #expect(sim.liveHeads[3].direction == .west)  // S rotated R
        }
    }

    /// The head cap suppresses spawns and announces each cap EPISODE once
    /// (Q8 as amended by the fix phase, F001): the first suppressed spawn
    /// emits the event; later suppressions in the same episode are silent.
    @Test func headCapSuppressesSpawns() throws {
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        for var sim in TestImplementations.all(rule: rule, headCap: 2) {
            sim.step(1)
            #expect(sim.liveHeads.count == 2, "first spawn reaches the cap")
            sim.step(3)
            #expect(sim.liveHeads.count == 2, "cap holds")
        }
        // Event check on the engine directly: one event, at step 2.
        let engine = try Simulator(rule: rule, headCap: 2)
        engine.step(6)
        let capEvents = engine.drainEvents().filter { event in
            if case .headCapReached(_, cap: 2) = event { return true }
            return false
        }
        #expect(capEvents == [.headCapReached(step: 2, cap: 2)])
        var reference = ReferenceSimulator(rule: rule, headCap: 2)
        reference.step(6)
        #expect(reference.events.filter {
            if case .headCapReached = $0 { return true }
            return false
        } == [.headCapReached(step: 2, cap: 2)])
    }

    /// Torus wrapping (§11.11): moves wrap; a trivial forward rule crosses
    /// the seam directly, and a full RL run stays in bounds on every
    /// implementation.
    @Test func torusWrapping() throws {
        let forward = ruleString("F")
        let head = Head(id: 0, position: cell(0, 3), direction: .north, state: 1)
        for var sim in TestImplementations.all(
            rule: forward, heads: [head], topology: .torus(width: 4, height: 4))
        {
            sim.step(1)
            #expect(sim.liveHeads[0].position == cell(0, 0), "N over the top edge wraps to y = 0")
        }

        for var sim in TestImplementations.all(
            rule: ruleString("RL"), topology: .torus(width: 4, height: 4))
        {
            for _ in 0..<50 {
                sim.step(1)
                let p = sim.liveHeads[0].position
                #expect(p.x >= 0 && p.x < 4 && p.y >= 0 && p.y < 4)
            }
            // Poincaré recurrence in miniature: 16 cells, finite states — the
            // configuration space is finite, so nothing can escape.
            #expect(sim.currentStats.distinctCellsVisited <= 16)
        }
    }
}
