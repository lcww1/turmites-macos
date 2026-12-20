import Foundation
import Testing
import TurmiteCore

/// SPEC.md §11.13 — the Gale-book presets (ch. 10's gray-cell ant, ch. 13's
/// bestiary rows) and the repetition-reduction property.
@Suite struct GaleBookTests {
    static func simulator(_ id: String) throws -> Simulator {
        let preset = try #require(
            PresetValidationTests.loadPresets().first { $0.id == id }, "preset \(id) shipped")
        let sim = try Simulator(
            rule: RuleText.detect(preset.rule).rule, initialCondition: preset.initial ?? .blank,
            topology: preset.topology ?? .infinite)
        sim.attachDetectors(.standard)
        return sim
    }

    static func events(_ sim: Simulator, to step: UInt64) -> [SimulationEvent] {
        var all: [SimulationEvent] = []
        while sim.stepCount < step, !sim.isDead {
            sim.step(Int(min(4096, step - sim.stepCount)))
            all += sim.drainEvents()
        }
        return all
    }

    /// Cohen's configuration (Gale Fig. 10.6): a bounded cycle of period 52,
    /// and the track bounding box never grows after the first full cycle.
    @Test func cohensAntIsBoundedWithPeriod52() throws {
        let sim = try Self.simulator("gale-cohen-bounded")
        sim.step(52)
        let box = try #require(sim.stats.trackBoundingBox)
        #expect(sim.stats.distinctCellsVisited == 16)
        let all = Self.events(sim, to: 20_000)
        let cycles = all.compactMap { event -> Int? in
            if case .boundedCycleDetected(_, let period, _) = event { return period }
            return nil
        }
        #expect(cycles == [52])
        #expect(sim.stats.trackBoundingBox == box, "the box never grows after one cycle")
        #expect(sim.stats.distinctCellsVisited == 16)
        #expect(
            !all.contains {
                if case .boundedCycleBroken = $0 { return true }
                return false
            })
        // The pose recurs exactly every 52 steps.
        let pose = sim.heads[0]
        sim.step(52)
        #expect(sim.heads[0] == pose)
    }

    /// The web spinner: a highway event by 12,000 (Gale 1998, p. 65).
    @Test func webSpinnerBuildsAHighwayByTwelveThousand() throws {
        let sim = try Self.simulator("gale-web-spinner")
        let all = Self.events(sim, to: 12_000)
        let highways = all.compactMap { event -> (UInt64, Int)? in
            if case .highwayDetected(let step, let period, _, _) = event { return (step, period) }
            return nil
        }
        #expect(highways.first.map { $0 == (9_216, 104) } == true, "\(highways)")
    }

    /// Ant 14 (RRRL): a highway with period 52.
    @Test func ant14HasAPeriod52Highway() throws {
        let sim = try Self.simulator("ant-14-rrrl")
        let all = Self.events(sim, to: 5_000)
        let highways = all.compactMap { event -> (UInt64, Int)? in
            if case .highwayDetected(let step, let period, _, _) = event { return (step, period) }
            return nil
        }
        #expect(highways.first.map { $0 == (256, 52) } == true, "\(highways)")
        #expect(sim.detectorReadout?.highways.map(\.readout.period) == [52])
    }

    /// Ant 27 (RRLRR): the ever-growing square spiral — no live highway or
    /// bounded cycle at 10⁶ (its straight sides trip the detector only
    /// transiently, Q20) and a monotone bounding box.
    @Test func ant27SpiralsWithoutAHighway() throws {
        #if DEBUG
            let budget: UInt64 = 200_000
        #else
            let budget: UInt64 = 1_000_000
        #endif
        let sim = try Self.simulator("ant-27-rrlrr")
        var lastArea = 0
        var detections = 0, retractions = 0
        while sim.stepCount < budget {
            sim.step(10_000)
            for event in sim.drainEvents() {
                switch event {
                case .highwayDetected, .boundedCycleDetected: detections += 1
                case .highwayBroken, .boundedCycleBroken: retractions += 1
                default: break
                }
            }
            let area = sim.stats.trackBoundingBox?.area ?? 0
            #expect(area >= lastArea, "the spiral only grows")
            lastArea = area
        }
        #expect(sim.detectorReadout?.highways.isEmpty == true, "no live highway or cycle at \(budget)")
        #expect(detections == retractions, "every transient straight-side announcement was retracted")
        #expect(detections <= 12, "Q20 keeps the chatter small: \(detections)")
        let box = try #require(sim.stats.trackBoundingBox)
        #expect(abs(box.width - box.height) <= 4, "a square spiral")
    }

    /// The first 100,000 steps of RLRL match RL after reducing symbols
    /// modulo two (Propp in Gale 1998, p. 94).
    @Test func ant10IsAnt2WithColoursReadModTwo() throws {
        let ant2 = try Simulator(rule: ruleString("RL"))
        let ant10 = try Simulator(rule: ruleString("RLRL"))
        for chunk in 0..<100 {
            ant2.step(1_000)
            ant10.step(1_000)
            #expect(ant2.heads[0] == ant10.heads[0], "pose at step \((chunk + 1) * 1_000)")
        }
        let box = try #require(ant10.stats.trackBoundingBox)
        var mismatches = 0
        for y in box.minY...box.maxY {
            for x in box.minX...box.maxX where ant10.symbol(at: cell(x, y)) % 2 != ant2.symbol(at: cell(x, y)) {
                mismatches += 1
            }
        }
        #expect(mismatches == 0)
    }
}
