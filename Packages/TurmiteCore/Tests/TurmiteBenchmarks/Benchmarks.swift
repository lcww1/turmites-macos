import Foundation
import Testing
import TurmiteCore
import TurmiteTestSupport

/// Performance benchmarks — SPEC.md §10. Meaningful numbers require
/// `swift test -c release --filter Benchmarks`; each test asserts the spec's
/// CI smoke threshold (25% of target) and prints measured vs the M1 bar
/// (50%) and the full target. Benchmarks are skipped in debug builds.
@Suite(.serialized) struct Benchmarks {
    static var isRelease: Bool {
        #if DEBUG
            false
        #else
            true
        #endif
    }

    private static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18
    }

    /// Best-of-N steps/second for a fresh simulator per repetition.
    private func measure(
        reps: Int = 3, warmup: Int, steps: Int, make: () throws -> Simulator
    ) rethrows -> Double {
        let clock = ContinuousClock()
        var best = 0.0
        for _ in 0..<reps {
            let sim = try make()
            sim.step(warmup)
            let elapsed = clock.measure { sim.step(steps) }
            best = max(best, Double(steps) / Self.seconds(elapsed))
        }
        return best
    }

    private func report(_ name: String, _ measured: Double, target: Double, unit: String) {
        let pct = measured / target * 100
        print(
            String(
                format: "BENCH %@: %.2fM %@ — target %.3gM, M1 bar %.3gM, smoke %.3gM (%.0f%% of target)",
                name, measured / 1e6, unit, target / 1e6, target / 2e6, target / 4e6, pct))
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func singleHeadRuleStringFastPath() throws {
        // §10: rule strings ≥ 20M steps/s. RL is reversible → no recording.
        let speed = try measure(warmup: 2_000_000, steps: 20_000_000) {
            try Simulator(rule: RuleStringCodec.parse("RL"))
        }
        report("single-head rule string (RL)", speed, target: 20e6, unit: "steps/s")
        #expect(speed >= 5e6, "CI smoke threshold: 25% of the 20M steps/s target")
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func singleHeadTableFastPath() throws {
        // §10: tables ≥ 10M steps/s. Turk's spiral turmite (2 states) is not
        // reversible, so the default configuration records into the undo
        // ring; measure both default and recording-off.
        let spiral = try RuleTableCodec.parse("Lb1 Fa2 / Rb1 Rb1")
        let recorded = try measure(warmup: 1_000_000, steps: 10_000_000) {
            try Simulator(rule: spiral)
        }
        let bare = try measure(warmup: 1_000_000, steps: 10_000_000) {
            try Simulator(rule: spiral, undoCapacity: 0)
        }
        report("single-head table (spiral, undo ring on)", recorded, target: 10e6, unit: "steps/s")
        report("single-head table (spiral, recording off)", bare, target: 10e6, unit: "steps/s")
        #expect(bare >= 2.5e6, "CI smoke threshold: 25% of the 10M steps/s target")
        #expect(recorded >= 2.5e6, "default configuration should hold the smoke threshold too")
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func singleHeadWithDetectors() throws {
        // M4: the §4.5 detector layer's overhead on the fast path. §10's
        // pinned targets are detectors-off; this documents the instrumented
        // rate (run-to-event and the Lab default run with detectors on).
        let speed = try measure(warmup: 2_000_000, steps: 20_000_000) {
            let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
            sim.attachDetectors(.standard)
            return sim
        }
        report("single-head rule string (RL, detectors on)", speed, target: 20e6, unit: "steps/s")
        #expect(speed >= 5e6, "detectors-on must still clear the §10 smoke threshold")
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func coveredTorusWithDetectors() throws {
        // Review F028: once a torus is fully visited the symmetry filter
        // passes forever, and the per-kind confirm attempts cost 5–40× the
        // throughput (64×64: 46M → 1.4M st/s). The witness pairs make a
        // failed scan O(1) per step; both sizes a user picks must clear the
        // §10 single-head smoke threshold with every detector on.
        for (w, h) in [(64, 64), (256, 256)] {
            let speed = try measure(warmup: 300_000, steps: 5_000_000) {
                let sim = try Simulator(
                    rule: RuleStringCodec.parse("RL"), topology: .torus(width: w, height: h))
                sim.attachDetectors(.standard)
                return sim
            }
            report("RL on a \(w)×\(h) torus, detectors on", speed, target: 20e6, unit: "steps/s")
            #expect(speed >= 5e6, "detectors-on torus must clear the §10 smoke threshold")
        }
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func multiHeadGeneralPath() throws {
        // §10 (an M5 acceptance target, reported for M1 visibility):
        // ≥ 2M head-steps/s at 1,000 heads.
        var rng = SplitMix64(seed: 0xBEEF)
        let heads = (0..<1_000).map { i in
            Head(
                id: UInt32(i),
                position: CellCoord(
                    x: Int32.random(in: -400...400, using: &rng),
                    y: Int32.random(in: -400...400, using: &rng)),
                direction: Direction.allCases.randomElement(using: &rng)!,
                state: 1)
        }
        let steps = 3_000  // 3M head-steps per repetition
        let clock = ContinuousClock()
        var best = 0.0
        for _ in 0..<3 {
            let sim = try Simulator(rule: RuleStringCodec.parse("RL"), heads: heads)
            sim.step(200)
            let elapsed = clock.measure { sim.step(steps) }
            best = max(best, Double(steps) * 1_000 / Self.seconds(elapsed))
        }
        report("multi-head general path (1,000 heads)", best, target: 2e6, unit: "head-steps/s")
        #expect(best >= 0.5e6, "CI smoke threshold: 25% of the 2M head-steps/s target (M5)")
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func multiHeadHundredThousandHeads() throws {
        // §10 (M5): ≥ 0.5M head-steps/s at 100k heads.
        var rng = SplitMix64(seed: 0xFACE)
        let heads = (0..<100_000).map { i in
            Head(
                id: UInt32(i),
                position: CellCoord(
                    x: Int32.random(in: -4_000...4_000, using: &rng),
                    y: Int32.random(in: -4_000...4_000, using: &rng)),
                direction: Direction.allCases.randomElement(using: &rng)!,
                state: 1)
        }
        let steps = 40  // 4M head-steps per repetition
        let clock = ContinuousClock()
        var best = 0.0
        for _ in 0..<3 {
            let sim = try Simulator(rule: RuleStringCodec.parse("RL"), heads: heads)
            sim.step(5)
            let elapsed = clock.measure { sim.step(steps) }
            best = max(best, Double(steps) * 100_000 / Self.seconds(elapsed))
        }
        report("multi-head general path (100k heads)", best, target: 0.5e6, unit: "head-steps/s")
        #expect(best >= 0.125e6, "CI smoke threshold: 25% of the 0.5M head-steps/s target (M5)")
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func langtonHundredMillionStepsMemory() throws {
        // §10: memory for a 10⁸-step RL run < 350 MB (incl. track plane);
        // also grounds the jump-to-10⁹ extrapolation.
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        let clock = ContinuousClock()
        let elapsed = clock.measure { sim.step(100_000_000) }
        let seconds = Self.seconds(elapsed)
        let speed = 1e8 / seconds
        let footprint = sim.gridFootprint
        let megabytes = Double(footprint.bytes) / 1_048_576
        print(
            String(
                format:
                    "BENCH RL 10⁸ steps: %.1f s (%.2fM steps/s) — %d tiles, %.0f MB grid (target < 350 MB); projected jump to 10⁹: %.0f s (target ≤ 60 s)",
                seconds, speed / 1e6, footprint.tileCount, megabytes, 1e9 / speed))
        #expect(megabytes < 350, "§10 memory target for the 10⁸-step RL run")
        #expect(sim.stepCount == 100_000_000)
        // §10's "jump to 10⁹ ≤ 60 s": the projection was printed but never
        // asserted (review F095) — 25% of target, like every other row.
        #expect(1e9 / speed <= 240, "CI smoke threshold: a 10⁹-step jump projects under 4× the 60 s target")
    }

    /// §10's jump row through the actor itself — the adaptive chunking and
    /// its per-chunk cancellation checks are what a Library landmark jump
    /// runs on (review F095: only `Simulator.step` was ever timed).
    @Test(.enabled(if: Benchmarks.isRelease))
    func jumpThroughTheControllerIsPaced() async throws {
        let controller = try SimulationController(rule: RuleStringCodec.parse("RL"))
        let clock = ContinuousClock()
        let elapsed = await clock.measure { _ = await controller.jump(toStep: 100_000_000) }
        let seconds = Self.seconds(elapsed)
        #expect(await controller.currentStepCount == 100_000_000)
        print(
            String(
                format: "BENCH controller jump to 10⁸: %.1f s — projected 10⁹: %.0f s (target ≤ 60 s, smoke ≤ 240 s)",
                seconds, seconds * 10))
        #expect(seconds * 10 <= 240, "CI smoke threshold: 25% of §10's 60 s jump target")
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func replicatorOneGeneration() throws {
        // §12 M6 acceptance: one full self-replication (7,537,601 steps of
        // the 20-state constructor on Appendix 3's pattern — QUESTIONS Q22)
        // in ≤ 2 s. Loads the shipped preset so the benchmark is the
        // artefact the Library jumps to.
        // One shared loader for the app's presets (review F092).
        let preset = try #require(try PresetFixtures.load().first { $0.id == "turk-replicator" })
        let sim = try Simulator(
            rule: RuleText.detect(preset.rule).rule,
            initialCondition: try #require(preset.initial), topology: .infinite)
        let clock = ContinuousClock()
        let elapsed = clock.measure { sim.step(7_537_601) }
        let seconds = Self.seconds(elapsed)
        print(
            String(
                format: "BENCH self-replicator, one generation (7,537,601 steps): %.2f s (%.1fM steps/s) — target ≤ 2 s",
                seconds, 7_537_601 / seconds / 1e6))
        // Asserted at 25% of the 2 s target (review F091): the figure is
        // printed above; a loaded or throttled machine must not fail the suite.
        #expect(seconds <= 8, "M6 acceptance: replicator ≤ 2 s target (asserted at 8 s)")
        #expect(sim.heads[0].position == CellCoord(x: 55, y: 1))
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func algebraicStepBackSpeed() throws {
        // Reversal (§4.4) should run at forward-like speed so 50k/50k round
        // trips and backward scrubbing feel instant. Report-only.
        let sim = try Simulator(rule: RuleStringCodec.parse("RL"))
        sim.step(20_000_000)
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = sim.stepBack(10_000_000) }
        let speed = 1e7 / Self.seconds(elapsed)
        print(String(format: "BENCH algebraic step-back (RL): %.2fM steps/s", speed / 1e6))
        #expect(sim.stepCount == 10_000_000)
    }

    @Test(.enabled(if: Benchmarks.isRelease))
    func surveyExhaustiveN6() async {
        // §10: Survey, exhaustive n = 6 {L,R} (64 rules × 10⁶ steps) ≤ 30 s
        // on 8 performance cores. The 32 canonical L-first runs stand for
        // the mirror pairs (§9.5 canonicalisation) — that IS the survey of
        // the 64-rule space. Wall-clock valve set high: budgets decide.
        let start = ContinuousClock.now
        let rows = await SurveyRunner.run(
            scope: SurveyScope(kind: .exhaustiveLR(minLength: 6, maxLength: 6)),
            budget: SurveyBudget(maxSteps: 1_000_000, wallClockSeconds: 100_000))
        let seconds = Self.seconds(ContinuousClock.now - start)
        print(
            String(
                format: "BENCH survey exhaustive n=6 (32 canonical runs × 10⁶): %.1f s — target ≤ 30 s, smoke ≤ 120 s",
                seconds))
        #expect(rows.count == 32)
        #expect(seconds <= 120, "CI smoke threshold: 4× the 30 s target")
    }
}
