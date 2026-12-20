import Testing
@_spi(Testing) import TurmiteCore

/// SPEC.md §11.3 — landmark goldens: pose + FNV-1a digest at the pinned
/// steps.
///
/// STATUS: **FROZEN.** Engine-generated in session 1, human-reviewed and
/// approved by the author in session 3 after §11.1's cross-checks, §11.2's
/// pins, and the OEIS A255938 golden were demonstrated green at full release
/// scale. Do not regenerate these values: a mismatch here is a regression in
/// engine semantics (or in the Q3 digest stream), not a golden to refresh.
/// Consistency anchor: RL @ 12's cell count (8) equals the published
/// A255938(12).
@Suite struct LandmarkGoldenTests {
    struct FrozenLandmark {
        let rule: String
        let step: UInt64
        let position: CellCoord
        let direction: Direction
        let state: UInt8
        let nonBlankCells: Int
        let digest: UInt64
    }

    /// Approved landmark table (§11.3): RL {12, 500, 10⁴, 11,200},
    /// RRL {150, 786}, RRLL {16,464}, RRLR {250,000}.
    static let frozen: [FrozenLandmark] = [
        FrozenLandmark(
            rule: "RL", step: 12, position: CellCoord(x: -2, y: 0), direction: .north,
            state: 1, nonBlankCells: 8, digest: 0x3BD0_5025_7047_2019),
        FrozenLandmark(
            rule: "RL", step: 500, position: CellCoord(x: 6, y: 4), direction: .south,
            state: 1, nonBlankCells: 62, digest: 0x5B57_D7E7_668B_AC58),
        FrozenLandmark(
            rule: "RL", step: 10_000, position: CellCoord(x: -16, y: 10), direction: .north,
            state: 1, nonBlankCells: 720, digest: 0x53D9_03DD_D6F7_EFC2),
        FrozenLandmark(
            rule: "RL", step: 11_200, position: CellCoord(x: -38, y: -16), direction: .north,
            state: 1, nonBlankCells: 860, digest: 0x611F_7660_B168_C499),
        FrozenLandmark(
            rule: "RRL", step: 150, position: CellCoord(x: 5, y: -9), direction: .south,
            state: 1, nonBlankCells: 22, digest: 0x2AE6_9AC6_89D7_4473),
        FrozenLandmark(
            rule: "RRL", step: 786, position: CellCoord(x: 39, y: -43), direction: .north,
            state: 1, nonBlankCells: 95, digest: 0xC525_B925_F8D4_1BB1),
        FrozenLandmark(
            rule: "RRLL", step: 16_464, position: CellCoord(x: 0, y: 0), direction: .north,
            state: 1, nonBlankCells: 360, digest: 0xF182_417E_A76B_C4A5),
        FrozenLandmark(
            rule: "RRLR", step: 250_000, position: CellCoord(x: 40, y: 32), direction: .south,
            state: 1, nonBlankCells: 5_998, digest: 0xC7CC_B1F1_39AB_A8FA),
    ]

    /// Approved RF counting milestones (QUESTIONS.md Q4): (step, cells,
    /// digest) at each of the first 10 returns to the home cell — and the
    /// only home visits in that range.
    static let frozenRFHomeVisits: [(step: UInt64, cells: Int, digest: UInt64)] = [
        (4, 4, 0xC9E6_B834_EFB7_AA8B),
        (12, 4, 0xC002_4A81_11EF_1943),
        (16, 8, 0xAAEF_2EAE_95E9_21A7),
        (28, 4, 0x32D2_EDE0_1182_B59F),
        (32, 8, 0x8E26_DBAE_86AB_A1A3),
        (40, 8, 0x6B67_004A_E9FB_C37B),
        (44, 12, 0xA992_6CB5_605A_C4CF),
        (60, 4, 0x3183_0138_9C28_7B67),
        (64, 8, 0x0C89_74E6_3B96_A38B),
        (72, 8, 0xB158_E5FA_380B_DD63),
    ]

    @Test func frozenLandmarks() throws {
        var previous: (rule: String, fast: Simulator, general: Simulator)?
        for landmark in Self.frozen {
            let fast: Simulator
            let general: Simulator
            if let p = previous, p.rule == landmark.rule {
                (fast, general) = (p.fast, p.general)
            } else {
                fast = try Simulator(rule: RuleStringCodec.parse(landmark.rule))
                general = try Simulator(rule: RuleStringCodec.parse(landmark.rule))
                general.forceGeneralPath = true
            }
            fast.step(Int(landmark.step - fast.stepCount))
            general.step(Int(landmark.step - general.stepCount))

            let label = "\(landmark.rule) @ \(landmark.step)"
            let head = try #require(fast.heads.first, "\(label): head alive")
            #expect(head.position == landmark.position, "\(label): position")
            #expect(head.direction == landmark.direction, "\(label): direction")
            #expect(head.state == landmark.state, "\(label): state")
            #expect(
                fast.stats.nonBlankCellCount == landmark.nonBlankCells,
                "\(label): non-blank cells")
            #expect(fast.digest() == landmark.digest, "\(label): digest")
            #expect(general.digest() == landmark.digest, "\(label): general path digest")
            previous = (landmark.rule, fast, general)
        }
    }

    @Test func frozenRFCountingMilestones() throws {
        let sim = try Simulator(rule: RuleStringCodec.parse("RF"))
        var visits: [(step: UInt64, cells: Int, digest: UInt64)] = []
        while sim.stepCount < Self.frozenRFHomeVisits.last!.step {
            sim.step(1)
            if sim.heads[0].position == CellCoord(x: 0, y: 0) {
                visits.append((sim.stepCount, sim.stats.nonBlankCellCount, sim.digest()))
                #expect(sim.heads[0].direction == .north && sim.heads[0].state == 1)
            }
        }
        #expect(visits.count == Self.frozenRFHomeVisits.count, "exactly 10 home visits by step 72")
        for (observed, expected) in zip(visits, Self.frozenRFHomeVisits) {
            #expect(observed.step == expected.step, "home visit step")
            #expect(observed.cells == expected.cells, "cells @ \(expected.step)")
            #expect(observed.digest == expected.digest, "digest @ \(expected.step)")
        }
    }
}
