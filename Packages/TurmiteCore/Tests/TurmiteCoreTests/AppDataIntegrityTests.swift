import Foundation
import Testing
@testable import TurmiteCore

/// Engine support for the fix phase's Batch 4 (report §8 "App data integrity
/// and visibility"): what the Lab fits and exports must not depend on which
/// mirror payloads happen to be resident (F115) or on the visit-only track
/// box (F180).
@Suite struct AppDataIntegrityTests {
    /// F115: §7.8 eviction must not shrink the fit — an evicted region counts
    /// at its 64×64 granularity, exactly as a resident inked region does.
    @Test func inkedBoundsSurviveEviction() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.step(200_000)  // the highway: dozens of regions along a diagonal
        var mirror = WorldMirror()
        mirror.apply(sim.snapshot(dirtySince: 0))
        let full = try #require(mirror.inkedBounds)
        #expect(mirror.tiles.count > 16)

        mirror.evictPayloads(keepingNearest: CellCoord(x: 0, y: 0), maximumTiles: 4)
        #expect(mirror.tiles.count == 4 && !mirror.evictedOrigins.isEmpty)
        let after = try #require(mirror.inkedBounds)
        // Never smaller than the fully resident fit …
        #expect(after.minX <= full.minX && after.minY <= full.minY)
        #expect(after.maxX >= full.maxX && after.maxY >= full.maxY)
        // … and exactly the union of the resident inked regions with the
        // evicted regions' 64×64 rects.
        var expected = full
        for origin in mirror.evictedOrigins {
            expected.formUnion(origin)
            expected.formUnion(CellCoord(x: origin.x + 63, y: origin.y + 63))
        }
        #expect(after == expected)

        // Re-materialising every evicted region restores the resident answer.
        let everything = CellRect(minX: after.minX, minY: after.minY, maxX: after.maxX, maxY: after.maxY)
        mirror.reinsert(sim.snapshotRegion(everything))
        #expect(mirror.evictedOrigins.isEmpty)
        #expect(mirror.inkedBounds == full)
    }

    /// F180: a pattern's cells no head has visited lie outside the track box
    /// (a visit-only high-water mark) but inside the non-blank box — the
    /// extent the §7 exports union with it.
    @Test func nonBlankBoundingBoxCoversUnvisitedCells() throws {
        let blank = try Simulator(rule: RuleStringCodec.parse("RL"))
        #expect(blank.nonBlankBoundingBox() == nil)

        let sim = try Simulator(
            rule: RuleStringCodec.parse("RL"),
            cells: [CellCoord(x: 40, y: -30): 1, CellCoord(x: -7, y: 12): 1])
        #expect(sim.stats.trackBoundingBox == CellRect(cell: CellCoord(x: 0, y: 0)))
        #expect(sim.nonBlankBoundingBox() == CellRect(minX: -7, minY: -30, maxX: 40, maxY: 12))
        sim.step(500)
        let track = try #require(sim.stats.trackBoundingBox)
        let inked = try #require(sim.nonBlankBoundingBox())
        #expect(inked.minX <= -7 && inked.maxX >= 40 && inked.minY <= -30 && inked.maxY >= 12)
        #expect(track.width < inked.width || track.height < inked.height)

        // A torus reports in its own coordinates.
        let torus = try Simulator(
            rule: RuleStringCodec.parse("RL"), cells: [CellCoord(x: 30, y: 31): 1],
            topology: .torus(width: 32, height: 32))
        #expect(torus.nonBlankBoundingBox() == CellRect(cell: CellCoord(x: 30, y: 31)))
    }

    /// Post-batch review: the torus's non-blank walk is allocation-free and
    /// keeps the list's row-major order (index ascending) — the order the
    /// pattern export and the sorted export were built on.
    @Test func torusNonBlankWalkMatchesTheList() throws {
        let sim = try Simulator(
            rule: RuleStringCodec.parse("RL"), topology: .torus(width: 48, height: 40))
        sim.step(3_000)
        var walked: [(CellCoord, UInt8)] = []
        sim.forEachNonBlankCellFast { x, y, symbol in walked.append((CellCoord(x: x, y: y), symbol)) }
        #expect(!walked.isEmpty)
        let sorted = sim.nonBlankCellsSorted()
        #expect(walked.count == sorted.count)
        #expect(Set(walked.map(\.0)) == Set(sorted.map(\.cell)))
        for (cell, symbol) in walked {
            #expect(sorted.first { $0.cell == cell }?.symbol == symbol)
        }
        // Row-major, index ascending.
        for pair in zip(walked, walked.dropFirst()) {
            let a = Int(pair.0.0.y) * 48 + Int(pair.0.0.x)
            let b = Int(pair.1.0.y) * 48 + Int(pair.1.0.x)
            #expect(a < b)
        }
        #expect(sim.nonBlankBoundingBox() != nil)
    }

    /// Fix phase Batch 5 (F017): the streamed digest equals an FNV-1a over
    /// the sorted cell list — the canonical (y, x) order Q3 pins — on a
    /// plane run with negative coordinates, a far-negative start, and a
    /// torus. (The frozen goldens pin the plane stream absolutely; this is
    /// the direct statement of the equivalence.)
    @Test func streamedDigestMatchesTheSortedList() throws {
        func reference(_ sim: Simulator) -> UInt64 {
            var hash = FNV1a()
            hash.mix(sim.stepCount)
            hash.mix(UInt32(sim.heads.count))
            for head in sim.heads {
                hash.mix(head.id)
                hash.mix(UInt32(bitPattern: head.position.x))
                hash.mix(UInt32(bitPattern: head.position.y))
                hash.mix(head.direction.rawValue)
                hash.mix(head.state)
            }
            for (cell, symbol) in sim.nonBlankCellsSorted() {
                hash.mix(UInt32(bitPattern: cell.x))
                hash.mix(UInt32(bitPattern: cell.y))
                hash.mix(symbol)
            }
            return hash.value
        }
        let plane = try Simulator(rule: RuleStringCodec.parse("RL"))
        plane.step(12_000)
        #expect(plane.digest() == reference(plane))
        let far = try Simulator(
            rule: RuleStringCodec.parse("RRLL"),
            heads: [Head(id: 0, position: CellCoord(x: -5_000, y: -7_000), direction: .west, state: 1)])
        far.step(20_000)
        #expect(far.digest() == reference(far))
        let torus = try Simulator(
            rule: RuleStringCodec.parse("RL"), topology: .torus(width: 100, height: 37))
        torus.step(8_000)
        #expect(torus.digest() == reference(torus))
    }

    // MARK: Document format v3 (QUESTIONS.md Q29)

    /// The replay fallback's premise: (rule, initial condition, cap) replays
    /// to the same world, and the cap discriminates — a spawn rule saved
    /// under one cap and replayed under another is a different world.
    @Test func replayReproducesTheDigestUnderTheSameHeadCap() throws {
        let rule = try RuleTableCodec.parse("Fb1[B1] Fa1[B1]")
        let initial = InitialCondition(
            components: [
                .randomRegion(
                    RandomRegion(
                        rect: CellRect(minX: -8, minY: -8, maxX: 8, maxY: 8),
                        weights: [0.6, 0.4], seed: 11))
            ],
            heads: [.initial])
        func digest(cap: Int, steps: Int) throws -> UInt64 {
            let sim = try Simulator(rule: rule, initialCondition: initial, headCap: cap)
            sim.step(steps)
            return sim.digest()
        }
        let saved = try digest(cap: 64, steps: 2_000)
        #expect(try digest(cap: 64, steps: 2_000) == saved)
        #expect(try digest(cap: 128, steps: 2_000) != saved)
        #expect(try digest(cap: 64, steps: 2_001) != saved)
    }

    /// `canSpawn` names the rules whose documents carry their cap.
    @Test func canSpawnNamesTheSpawningRules() throws {
        #expect(!ruleString("RL").canSpawn)
        #expect(!(try RuleTableCodec.parse("Lb1 Fa2 / Rb1 Rb1")).canSpawn)
        #expect(try RuleTableCodec.parse("Fb1[B1] Fa1[B1]").canSpawn)
    }
}
