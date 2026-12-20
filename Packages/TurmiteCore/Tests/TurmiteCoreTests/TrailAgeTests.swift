import Foundation
import Testing
import TurmiteCore

/// Trail-age plane (SPEC.md §5.2): optional, allocated only while enabled,
/// recording the step of each cell's most recent head visit; rewind clears
/// it (a cell's previous visit time is unknowable backwards).
@Suite struct TrailAgeTests {
    static func age(of cell: CellCoord, in sim: Simulator) -> UInt32? {
        let snapshot = sim.snapshot(dirtySince: 0)
        for tile in snapshot.dirtyTiles {
            guard let ages = tile.ages,
                cell.x >= tile.origin.x, cell.x < tile.origin.x + Int32(tile.width),
                cell.y >= tile.origin.y, cell.y < tile.origin.y + Int32(tile.height)
            else { continue }
            let local =
                Int(cell.y - tile.origin.y) * tile.width + Int(cell.x - tile.origin.x)
            return ages[local]
        }
        return nil
    }

    @Test func disabledByDefaultAndCostFree() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        #expect(!sim.trailAgesEnabled)
        sim.step(10_000)
        let baseline = sim.gridFootprint.bytes
        // No age plane exists; snapshots carry nil.
        #expect(sim.snapshot(dirtySince: 0).dirtyTiles.allSatisfy { $0.ages == nil })
        sim.setTrailAges(enabled: true)
        sim.step(1)
        #expect(sim.gridFootprint.bytes > baseline)
        sim.setTrailAges(enabled: false)
        #expect(sim.gridFootprint.bytes == baseline)
        #expect(sim.snapshot(dirtySince: 0).dirtyTiles.allSatisfy { $0.ages == nil })
    }

    @Test func agesRecordVisitStepsOnTheFastPath() throws {
        // Trivial R: the head circles (0,0)→(1,0)→(1,-1)→(0,-1)→(0,0)…
        let sim = try Simulator(rule: RuleStringCodec.parse("R"))
        sim.setTrailAges(enabled: true)
        // Enabling stamps the current head cell as visited "now" (step 0).
        #expect(Self.age(of: CellCoord(x: 0, y: 0), in: sim) == 1)
        sim.step(3)
        // Stored value = low-32 visit step + 1.
        #expect(Self.age(of: CellCoord(x: 1, y: 0), in: sim) == 2)
        #expect(Self.age(of: CellCoord(x: 1, y: -1), in: sim) == 3)
        #expect(Self.age(of: CellCoord(x: 0, y: -1), in: sim) == 4)
        // Revisits refresh: after 4 more steps the loop repaints (0,0) at
        // step 4 and (1,0) at step 5.
        sim.step(2)
        #expect(Self.age(of: CellCoord(x: 0, y: 0), in: sim) == 5)
        #expect(Self.age(of: CellCoord(x: 1, y: 0), in: sim) == 6)
    }

    @Test func midRunEnableSeedsOnlyTheHeads() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.step(100)
        sim.setTrailAges(enabled: true)
        let head = sim.heads[0].position
        #expect(Self.age(of: head, in: sim) == 101)
        var nonZero = 0
        for tile in sim.snapshot(dirtySince: 0).dirtyTiles {
            for value in tile.ages ?? [] where value != 0 { nonZero += 1 }
        }
        #expect(nonZero == 1)
    }

    @Test func rewindClearsAges() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.step(100)
        sim.setTrailAges(enabled: true)
        sim.step(50)
        _ = sim.stepBack(10)
        #expect(sim.trailAgesEnabled)
        var nonZero = 0
        for tile in sim.snapshot(dirtySince: 0).dirtyTiles {
            for value in tile.ages ?? [] where value != 0 { nonZero += 1 }
        }
        #expect(nonZero == 0)
        // Fresh visits record again after the rewind.
        sim.step(1)
        #expect(Self.age(of: sim.heads[0].position, in: sim) == 142)
    }

    /// F016: a rewind clears the ages by bumping an epoch, not by memsetting
    /// and re-stamping every aged tile — so the next pull returns only the
    /// tiles the rewind actually touched, and untouched tiles report no
    /// ages (a stale plane) until a visit zeroes them lazily.
    @Test func stepBackDirtiesOnlyTheRewoundTiles() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.setTrailAges(enabled: true)
        sim.step(60_000)
        let before = sim.snapshot(dirtySince: 0)
        #expect(before.dirtyTiles.count >= 8, "the highway spans tiles: \(before.dirtyTiles.count)")
        #expect(before.dirtyTiles.filter { $0.ages != nil }.count >= 8)
        let epochBefore = before.trailEpoch
        _ = sim.stepBack(50)
        let after = sim.snapshot(dirtySince: before.generation)
        #expect(after.trailEpoch != epochBefore)
        #expect(after.dirtyTiles.count <= 2, "only the rewound tiles are dirty: \(after.dirtyTiles.count)")
        #expect(after.dirtyTiles.allSatisfy { $0.ages == nil }, "a rewound plane is stale, not re-sent")
        // A full re-pull sees no stale ages anywhere; a fresh visit lazily
        // zeroes its plane and records again.
        #expect(sim.snapshot(dirtySince: 0).dirtyTiles.allSatisfy { $0.ages == nil })
        sim.step(1)
        let visited = sim.snapshot(dirtySince: 0).dirtyTiles.filter { $0.ages != nil }
        #expect(visited.count == 1)
        var nonZero = 0
        for value in visited[0].ages ?? [] where value != 0 { nonZero += 1 }
        #expect(nonZero == 1)
        #expect(Self.age(of: sim.heads[0].position, in: sim) == 59_952)
    }

    /// F037: the age-plane byte count is O(1), and exact while the overlay
    /// is on (planes come and go per tile).
    @Test func agePlaneAccountingIsExact() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.step(20_000)
        sim.setTrailAges(enabled: true)
        sim.step(20_000)
        let withPlanes = sim.gridFootprint.bytes
        let planes = sim.snapshot(dirtySince: 0).dirtyTiles.filter { $0.ages != nil }.count
        #expect(planes > 1)
        sim.setTrailAges(enabled: false)
        #expect(withPlanes == sim.gridFootprint.bytes + planes * 4_096 * 4)
        #expect(sim.snapshot(dirtySince: 0).dirtyTiles.allSatisfy { $0.ages == nil })
    }

    @Test func generalPathRecordsEveryHead() throws {
        let rule = try RuleStringCodec.parse("RL")
        let sim = try Simulator(
            rule: rule,
            initialCondition: InitialCondition(heads: [
                Head(id: 0, position: CellCoord(x: 0, y: 0), direction: .north, state: 1),
                Head(id: 1, position: CellCoord(x: 10, y: 0), direction: .south, state: 1),
            ]))
        sim.setTrailAges(enabled: true)
        sim.step(1)
        for head in sim.heads {
            #expect(Self.age(of: head.position, in: sim) == 2)
        }
    }

    @Test func torusAgesWrap() throws {
        let sim = try Simulator(
            rule: RuleStringCodec.parse("RL"),
            initialCondition: InitialCondition(heads: [
                Head(id: 0, position: CellCoord(x: 0, y: 0), direction: .west, state: 1)
            ]),
            topology: .torus(width: 8, height: 8))
        sim.setTrailAges(enabled: true)
        sim.step(1)
        // R from west heading → north; blank cell turns right… the head
        // moved somewhere wrapped: its recorded cell is its live position.
        #expect(Self.age(of: sim.heads[0].position, in: sim) == 2)
    }


    /// F002 (fix phase Batch 4): switching the overlay off frees the mirror's
    /// planes on the next pull — not when each region happens to be re-sent
    /// — and switching it back on never re-shows a pre-disable age.
    @Test func disablingTrailAgesDropsMirrorPlanes() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.setTrailAges(enabled: true)
        sim.step(5_000)
        var mirror = WorldMirror()
        mirror.apply(sim.snapshot(dirtySince: 0))
        let withPlanes = mirror.payloadBytes
        #expect(mirror.tiles.values.contains { mirror.currentAges(of: $0) != nil })

        sim.setTrailAges(enabled: false)
        let disabled = sim.snapshot(dirtySince: mirror.generation)
        #expect(disabled.dirtyTiles.isEmpty, "disabling re-sends no region")
        mirror.apply(disabled)
        #expect(mirror.tiles.values.allSatisfy { $0.ages == nil })
        #expect(mirror.payloadBytes < withPlanes)
        #expect(mirror.payloadBytes == mirror.tiles.values.reduce(0) { $0 + $1.payloadBytes })

        // Run on without the overlay, then re-enable: only the head's cell
        // carries an age — no old plane resurfaces through the mirror.
        sim.step(3_000)
        mirror.apply(sim.snapshot(dirtySince: mirror.generation))
        sim.setTrailAges(enabled: true)
        mirror.apply(sim.snapshot(dirtySince: mirror.generation))
        var stamped = 0
        for tile in mirror.tiles.values {
            for value in mirror.currentAges(of: tile) ?? [] where value != 0 { stamped += 1 }
        }
        #expect(stamped == 1)
    }
}
