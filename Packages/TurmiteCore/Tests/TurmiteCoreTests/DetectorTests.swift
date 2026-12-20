import Foundation
import Testing
@_spi(Testing) import TurmiteCore

/// SPEC.md §11.4 — the detector suite: highways, bounded cycles, and
/// exact-step symmetry. Landmark steps asserted here are engine-verified
/// against the reference-simulator diagnostics (RL's central symmetries at
/// 184/368/472 match GPST Fig. 1 exactly under the §2.5 conventions).
@Suite struct DetectorTests {
    private func makeSimulator(
        _ rule: MachineRule,
        cells: [CellCoord: UInt8] = [:],
        options: DetectorOptions = .standard
    ) -> Simulator {
        let simulator = try! Simulator(rule: rule, cells: cells)
        simulator.attachDetectors(options)
        return simulator
    }

    private func events(
        of simulator: Simulator, upTo limit: UInt64, stepping: Int = 1 << 16
    ) -> [SimulationEvent] {
        var collected: [SimulationEvent] = []
        while simulator.stepCount < limit, !simulator.isDead {
            simulator.step(Int(min(UInt64(stepping), limit - simulator.stepCount)))
            collected.append(contentsOf: simulator.drainEvents())
        }
        return collected
    }

    // MARK: Highways & bounded cycles (§11.4)

    @Test func langtonHighwayByThirteenThousand() {
        let simulator = makeSimulator(ruleString("RL"))
        let all = events(of: simulator, upTo: 13_000)
        let highway = all.compactMap { event -> (UInt64, Int, CellCoord)? in
            if case .highwayDetected(let step, let period, let drift, _) = event {
                return (step, period, drift)
            }
            return nil
        }
        #expect(!highway.isEmpty, "RL must fire a highway event by 13,000")
        if let (step, period, drift) = highway.first {
            #expect(period == 104)
            #expect(step <= 13_000)
            // Two cells diagonally per 104-step cycle (§2.2; southwest under
            // the §2.5 north start, QUESTIONS.md Q11).
            #expect(abs(drift.x) == 2 && abs(drift.y) == 2)
        }
        // The detection must still be live at the end (never retracted).
        #expect(simulator.detectorReadout?.highways.first?.readout.period == 104)
    }

    @Test func rrlHighwayByOneThousand() {
        let simulator = makeSimulator(ruleString("RRL"))
        let all = events(of: simulator, upTo: 1_000)
        let periods = all.compactMap { event -> Int? in
            if case .highwayDetected(_, let period, _, _) = event { return period }
            return nil
        }
        #expect(periods.first == 18, "RRL builds its period-18 highway after ~150 steps")
    }

    @Test func rrlrHighwayByThreeHundredThousand() {
        let simulator = makeSimulator(ruleString("RRLR"))
        let all = events(of: simulator, upTo: 300_000)
        let periods = all.compactMap { event -> Int? in
            if case .highwayDetected(_, let period, _, _) = event { return period }
            return nil
        }
        // Engine-verified: the smallest pose period of RRLR's highway is
        // 384, stable through 10⁶ steps, and lag 388 does NOT repeat.
        // Stewart 1994 and Gale 1998 both print "388" (one Propp
        // measurement, propagated); our own goldens govern per SPEC §2.2 —
        // see QUESTIONS.md Q17.
        #expect(periods.contains(384), "RRLR's highway (pose period 384) onset ~250,000")
        #expect(simulator.detectorReadout?.highways.first?.readout.period == 384)
    }

    @Test func trivialRBoundedCycleByOneHundred() {
        let simulator = makeSimulator(ruleString("R"))
        let all = events(of: simulator, upTo: 100)
        let cycles = all.compactMap { event -> (UInt64, Int)? in
            if case .boundedCycleDetected(let step, let period, _) = event {
                return (step, period)
            }
            return nil
        }
        #expect(cycles.first?.1 == 4, "trivial R travels a 2×2 square: pose period 4")
        #expect((cycles.first?.0 ?? .max) <= 100)
    }

    @Test func rllNoHighwayInBudget() {
        #if DEBUG
            let budget: UInt64 = 200_000
        #else
            let budget: UInt64 = 1_000_000
        #endif
        let simulator = makeSimulator(ruleString("RLL"))
        let all = events(of: simulator, upTo: budget)
        for event in all {
            if case .highwayDetected = event {
                Issue.record("RLL must not report a highway (unresolved after 150M steps)")
            }
            if case .boundedCycleDetected = event {
                Issue.record("RLL must not report a bounded cycle")
            }
        }
    }

    // MARK: Symmetry (§11.4)

    @Test func langtonCentralSymmetriesAtExactSteps() {
        let simulator = makeSimulator(ruleString("RL"))
        let all = events(of: simulator, upTo: 500)
        let central = Set(
            all.compactMap { event -> UInt64? in
                if case .symmetryDetected(let step, .central) = event { return step }
                return nil
            })
        // GPST's times, reproduced exactly under §2.5 (engine-verified).
        #expect(central.isSuperset(of: [184, 368, 472]))
    }

    @Test func rrllBilateralAtSixteenThousand() {
        let simulator = makeSimulator(ruleString("RRLL"))
        // Exact-state check at the landmark: step precisely to 16,464.
        simulator.step(16_464)
        var mirrorEvents: [UInt64] = []
        for event in simulator.drainEvents() {
            if case .symmetryDetected(let step, let kind) = event, kind.isBilateral {
                mirrorEvents.append(step)
            }
        }
        let readout = simulator.detectorReadout!
        #expect(
            readout.symmetryLastHold[.mirrorHorizontal] == 16_464,
            "the track-with-symbols is mirror-symmetric at exactly 16,464 (Propp's beaver)")
        #expect(
            mirrorEvents.contains { $0 > 16_464 - 1_024 },
            "a bilateral symmetry event fires in the 16,464 era")

        // Recurring (§2.6's theorem): more bilateral episodes by 200k —
        // the book's next landmark is 186,848.
        var later: [UInt64] = []
        while simulator.stepCount < 200_000 {
            simulator.step(1 << 14)
            for event in simulator.drainEvents() {
                if case .symmetryDetected(let step, let kind) = event, kind.isBilateral {
                    later.append(step)
                }
            }
        }
        #expect(!later.isEmpty, "bilateral symmetry recurs after 16,464")
    }

    @Test func rfMirrorSymmetryAtHomeVisits() {
        let simulator = makeSimulator(ruleString("RF"))
        var sawMirrorEvent = false
        var checkedVisits = 0
        for _ in 1...400 {
            simulator.step(1)
            for event in simulator.drainEvents() {
                if case .symmetryDetected(_, let kind) = event, kind.isBilateral {
                    sawMirrorEvent = true
                }
            }
            let stats = simulator.stats
            // Check the RF counter's symmetry on each return home
            // (Turk 2025, §3) once the track reaches the
            // detector's minimum size.
            if simulator.heads.first?.position == cell(0, 0),
                stats.distinctCellsVisited >= 20
            {
                checkedVisits += 1
                let holds = simulator.detectorReadout!.symmetryLastHold
                let now = simulator.stepCount
                // Learn 6: even between powers of two, all three hold
                // at home, regardless of whether a new episode is logged.
                #expect(holds[.mirrorVertical] == now)
                #expect(holds[.mirrorHorizontal] == now)
                #expect(holds[.central] == now)
            }
        }
        #expect(checkedVisits > 0, "the run must reach post-threshold home visits")
        #expect(sawMirrorEvent)
    }

    /// The moment-filter's correctness net: for small single-head rules in
    /// the per-step-exact regime (track ≤ 4,096 cells), the suite's holding
    /// state must match a naïve full scan of the track-with-symbols at every
    /// step — on the plane, and on tori whose track straddles the seam
    /// (review F279) or covers the grid (review F028's witness pairs, which
    /// must skip the scan without ever changing its answer). False
    /// negatives here mean a filter-identity or frame derivation bug.
    @Test func symmetryFilterMatchesNaiveScan() {
        #if DEBUG
            let stepsPerRule = 800
            let torusSteps = 1_500
        #else
            let stepsPerRule = 3_000
            let torusSteps = 6_000
        #endif
        let rules: [(String, MachineRule)] = [
            ("RL", ruleString("RL")),
            ("RRLL", ruleString("RRLL")),
            ("RF", ruleString("RF")),
            ("RLLR", ruleString("RLLR")),
            ("RRLRR", ruleString("RRLRR")),
            ("(B)RL", ruleString("BRL", transient: 1)),
            ("LLRRLL", ruleString("LLRRLL")),
        ]
        for (name, rule) in rules {
            let simulator = makeSimulator(rule)
            var reference = ReferenceSimulator(rule: rule)
            compareHolds(name, simulator, &reference, steps: stepsPerRule, torus: nil)
        }
        // Tori: the default start wraps at once (seam frame); a 16×16 torus
        // is covered within the budget (the grid frame, every kind's filter
        // passing forever); a 24×16 torus has a non-square cover; the thin
        // tori are where a diagonal map that does not fold onto the torus
        // used to "confirm" symmetries of a column collapsed onto one cell
        // (post-batch review — the reference requires a bijection).
        for (name, rule, torus) in [
            ("RL seam", ruleString("RL"), (Int32(64), Int32(64))),
            ("RL covered", ruleString("RL"), (Int32(16), Int32(16))),
            ("RRLL covered", ruleString("RRLL"), (Int32(16), Int32(16))),
            ("RLLR oblong", ruleString("RLLR"), (Int32(24), Int32(16))),
            ("RRLR column", ruleString("RRLR"), (Int32(1), Int32(40))),
            ("RRLR row", ruleString("RRLR"), (Int32(40), Int32(1))),
            ("RF narrow", ruleString("RF"), (Int32(2), Int32(16))),
            ("RRLL tall", ruleString("RRLL"), (Int32(8), Int32(16))),
        ] {
            let topology = Topology.torus(width: Int(torus.0), height: Int(torus.1))
            let simulator = try! Simulator(rule: rule, topology: topology)
            simulator.attachDetectors(.standard)
            var reference = ReferenceSimulator(rule: rule, topology: topology)
            compareHolds(name, simulator, &reference, steps: torusSteps, torus: torus)
            if name == "RL seam" {
                let box = simulator.stats.trackBoundingBox!
                #expect(box.minX == 0 && box.maxX == 63, "precondition: the track straddles the seam")
            }
        }
    }

    private func compareHolds(
        _ name: String, _ simulator: Simulator, _ reference: inout ReferenceSimulator,
        steps: Int, torus: (Int32, Int32)?
    ) {
        for _ in 1...steps {
            simulator.step(1)
            reference.step(1)
            _ = simulator.drainEvents()
            guard reference.track.count >= 20 else { continue }
            let naive = naiveSymmetries(track: reference.track, grid: reference.grid, torus: torus)
            let holds = simulator.detectorReadout!.symmetryLastHold
            let now = simulator.stepCount
            for kind in SymmetryKind.allCases {
                let suiteHolds = holds[kind] == now
                let naiveHolds = naive.contains(kind)
                #expect(
                    suiteHolds == naiveHolds,
                    "\(name) step \(now) kind \(kind): suite \(suiteHolds) vs naive \(naiveHolds)"
                )
            }
        }
    }

    /// F083: outside the per-step-exact regime confirmations are amortised,
    /// so a reported hold is sound but a symmetric step may go unreported —
    /// except through the incremental continuation, which now survives a
    /// bbox that grows symmetrically (the mirror axes are the invariant, not
    /// the box). The Langton colonies are centrally symmetric by
    /// construction at every step, so the suite must report central at
    /// every step while any other reported kind must agree with the naive
    /// predicate and never lie in the future.
    @Test func colonyHoldsAreSoundAndCentralSymmetryIsExact() throws {
        #if DEBUG
            let pairSteps = 6_000, octetSteps = 1_500
        #else
            let pairSteps = 12_000, octetSteps = 6_000
        #endif
        let pair = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(2, 0), direction: .south, state: 1),
        ]
        let octet = [
            Head(id: 0, position: cell(2, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(0, -3), direction: .east, state: 1),
            Head(id: 2, position: cell(-3, -1), direction: .south, state: 1),
            Head(id: 3, position: cell(-1, 2), direction: .west, state: 1),
            Head(id: 4, position: cell(0, 2), direction: .north, state: 1),
            Head(id: 5, position: cell(2, -1), direction: .east, state: 1),
            Head(id: 6, position: cell(-1, -3), direction: .south, state: 1),
            Head(id: 7, position: cell(-3, 0), direction: .west, state: 1),
        ]
        for (name, heads, steps) in [("2-vant", pair, pairSteps), ("8-vant", octet, octetSteps)] {
            let simulator = try Simulator(rule: ruleString("RL"), heads: heads)
            simulator.attachDetectors(.standard)
            var reference = ReferenceSimulator(rule: ruleString("RL"), heads: heads)
            var largeTrackSteps = 0
            for _ in 1...steps {
                simulator.step(1)
                reference.step(1)
                _ = simulator.drainEvents()
                guard reference.track.count >= 20 else { continue }
                if reference.track.count > 1_024 { largeTrackSteps += 1 }
                let naive = naiveSymmetries(track: reference.track, grid: reference.grid, torus: nil)
                let holds = simulator.detectorReadout!.symmetryLastHold
                let now = simulator.stepCount
                for kind in SymmetryKind.allCases {
                    guard let held = holds[kind] else { continue }
                    #expect(held <= now, "\(name) step \(now): a hold in the future")
                    if held == now {
                        #expect(naive.contains(kind), "\(name) step \(now): unsound \(kind) hold")
                    }
                }
                #expect(naive.contains(.central), "\(name) step \(now): the colony lost its symmetry")
                #expect(holds[.central] == now, "\(name) step \(now): central not reported")
            }
            #expect(largeTrackSteps > 0, "\(name): the amortised regime was exercised")
        }
    }

    /// The symmetry event stream is a function of the trajectory alone:
    /// single steps, fixed 65,536-step chunks and the survey's doubling
    /// chunks must log identical (step, kind) lists. The Batch 3 witness
    /// pairs and scan-schedule fast exits must never consult batch-local
    /// state — an early cut did, and made LLRR's episode count depend on
    /// the chunking (883 vs 882) because the witness is chosen from
    /// per-instance tile order.
    @Test func symmetryEventStreamIsChunkIndependent() {
        #if DEBUG
            let limit: UInt64 = 60_000
        #else
            let limit: UInt64 = 200_000
        #endif
        func stream(chunk initial: Int, doubling: Bool) -> [String] {
            let simulator = makeSimulator(ruleString("LLRR"))
            var chunk = initial
            var out: [String] = []
            while simulator.stepCount < limit {
                simulator.step(Int(min(UInt64(chunk), limit - simulator.stepCount)))
                if doubling { chunk = min(chunk * 2, 65_536) }
                for event in simulator.drainEvents() {
                    if case .symmetryDetected(let step, let kind) = event { out.append("\(kind)@\(step)") }
                }
            }
            return out
        }
        let single = stream(chunk: 1, doubling: false)
        #expect(single.count > 50)
        #expect(stream(chunk: 65_536, doubling: false) == single)
        #expect(stream(chunk: 256, doubling: true) == single)
        #expect(stream(chunk: 7, doubling: false) == single)
    }

    /// F279: on a torus the symmetry frame is the shortest circular cover
    /// of the visited columns and rows, so a track straddling the seam has
    /// the same axes as its plane twin. RL from the default (0, 0) start on
    /// a 64×64 torus wraps within a few steps; its §11.4 symmetries must
    /// match the plane's and an interior start's, event for event.
    @Test func torusSymmetryMatchesPlaneAcrossTheSeam() throws {
        func symmetryEvents(_ simulator: Simulator) -> [String] {
            simulator.attachDetectors(.standard)
            return events(of: simulator, upTo: 500).compactMap { event in
                if case .symmetryDetected(let step, let kind) = event { return "\(kind)@\(step)" }
                return nil
            }
        }
        let plane = try Simulator(rule: ruleString("RL"))
        let seam = try Simulator(rule: ruleString("RL"), topology: .torus(width: 64, height: 64))
        let interior = try Simulator(
            rule: ruleString("RL"),
            heads: [Head(id: 0, position: cell(32, 32), direction: .north, state: 1)],
            topology: .torus(width: 64, height: 64))
        let expected = ["mirrorHorizontal@48", "central@96", "central@184", "central@368", "central@472"]
        #expect(symmetryEvents(plane) == expected)
        #expect(symmetryEvents(seam) == expected)
        #expect(symmetryEvents(interior) == expected)
        let box = try #require(seam.stats.trackBoundingBox)
        #expect(box.minX == 0 && box.maxX == 63 && box.minY == 0 && box.maxY == 63, "the seam run straddled")
        #expect(seam.detectorReadout?.symmetryLastHold == plane.detectorReadout?.symmetryLastHold)
    }

    /// The reference predicate — a direct port of the M3
    /// SymmetryScanDiagnostics (GPST's track-with-symbols about the track
    /// bbox centre), extended for tori with the pinned frame: per axis the
    /// shortest circular cover of the visited columns/rows (the largest
    /// empty gap's complement, the earliest such gap on ties; a fully
    /// visited axis keeps the grid frame), cells unwrapped into it, the
    /// plane maps applied there, and the images wrapped back. A symmetry
    /// is a BIJECTION of the track: the image set must have the track's
    /// size, which an into-the-track check alone does not prove once a
    /// wrapped map can fold distinct cells together (post-batch review).
    private func naiveSymmetries(
        track: Set<CellCoord>, grid: [CellCoord: UInt8], torus: (Int32, Int32)?
    ) -> Set<SymmetryKind> {
        guard !track.isEmpty else { return [] }
        func frame(_ values: [Int32], size: Int32?) -> (lo: Int64, hi: Int64) {
            let lo = Int64(values.min()!), hi = Int64(values.max()!)
            guard let size else { return (lo, hi) }
            let n = Int(size)
            var occupied = [Bool](repeating: false, count: n)
            for v in values { occupied[Int(v)] = true }
            guard let firstOccupied = occupied.firstIndex(of: true) else { return (lo, hi) }
            if !occupied.contains(false) { return (0, Int64(n) - 1) }
            var bestStart = -1, bestLength = 0
            var pos = firstOccupied, walked = 0
            while walked < n {
                while walked < n, occupied[pos] { pos = (pos + 1) % n; walked += 1 }
                if walked >= n { break }
                let start = pos
                var length = 0
                while walked < n, !occupied[pos] { pos = (pos + 1) % n; walked += 1; length += 1 }
                if length > bestLength || (length == bestLength && start < bestStart) {
                    bestLength = length
                    bestStart = start
                }
            }
            let coverStart = Int64((bestStart + bestLength) % n)
            return (coverStart, coverStart + Int64(n - bestLength) - 1)
        }
        let fx = frame(track.map(\.x), size: torus?.0)
        let fy = frame(track.map(\.y), size: torus?.1)
        let sx = fx.lo + fx.hi
        let sy = fy.lo + fy.hi
        func unwrap(_ c: CellCoord) -> (Int64, Int64) {
            var x = Int64(c.x), y = Int64(c.y)
            if let torus {
                if x < fx.lo { x += Int64(torus.0) }
                if y < fy.lo { y += Int64(torus.1) }
            }
            return (x, y)
        }
        func wrap(_ x: Int64, _ y: Int64) -> CellCoord {
            guard let torus else { return CellCoord(x: Int32(x), y: Int32(y)) }
            let w = Int64(torus.0), h = Int64(torus.1)
            return CellCoord(x: Int32(((x % w) + w) % w), y: Int32(((y % h) + h) % h))
        }

        func holds(_ map: (Int64, Int64) -> (Int64, Int64)) -> Bool {
            var images = Set<CellCoord>()
            for c in track {
                let (x, y) = unwrap(c)
                let (mx, my) = map(x, y)
                let m = wrap(mx, my)
                guard track.contains(m), grid[c] == grid[m] else { return false }
                images.insert(m)
            }
            return images.count == track.count
        }

        var kinds: Set<SymmetryKind> = []
        if holds({ (sx - $0, $1) }) { kinds.insert(.mirrorVertical) }
        if holds({ ($0, sy - $1) }) { kinds.insert(.mirrorHorizontal) }
        if holds({ (sx - $0, sy - $1) }) { kinds.insert(.central) }
        if (sx - sy).isMultiple(of: 2) {
            let d = (sx - sy) / 2
            if holds({ (d + $1, $0 - d) }) { kinds.insert(.diagonal) }
        }
        if (sx + sy).isMultiple(of: 2) {
            let s = (sx + sy) / 2
            if holds({ (s - $1, s - $0) }) { kinds.insert(.antidiagonal) }
        }
        return kinds
    }

    // MARK: Retraction, per-head detection & the head cap (Q19)

    /// The counting-loop vant used by the lifecycle tests: circles a 2×2
    /// square (pose period 4) incrementing the cells it loops over; a cell
    /// reaching the last symbol triggers `finale` on every later visit.
    private func countingLoopRule(symbols k: Int, finale: RuleEntry) throws -> MachineRule {
        var table: [RuleEntry] = []
        for symbol in 0..<k {
            if symbol == k - 1 {
                table.append(finale)
            } else {
                table.append(.turn(.right, write: UInt8(symbol + 1), next: 1))
            }
        }
        return try MachineRule(stateCount: 1, symbolCount: k, table: table)
    }

    /// Legacy §4.5 semantics, pinned via the Q19 knob: with
    /// `highwayMaxHeads = 1`, the first spawn retracts the bounded-cycle
    /// detection and suspends, exactly as before per-head detection.
    @Test func boundedCycleRetractsOnSpawn() throws {
        let rule = try countingLoopRule(
            symbols: 40,
            finale: .turn(.right, write: 39, next: 1, spawn: SpawnSpec(turn: .forward, state: 1)))
        let simulator = try Simulator(rule: rule, headCap: 64)
        var options = DetectorOptions()
        options.highwayMaxHeads = 1
        simulator.attachDetectors(options)
        let all = events(of: simulator, upTo: 250, stepping: 1)
        var sawDetection = false
        var sawRetraction = false
        var detectionStep: UInt64 = 0
        var retractionStep: UInt64 = 0
        for event in all {
            if case .boundedCycleDetected(let step, let period, let head) = event {
                sawDetection = true
                detectionStep = step
                #expect(period == 4)
                #expect(head == nil, "single-head detections carry no head id")
            }
            if case .boundedCycleBroken(let step, _, _) = event {
                sawRetraction = true
                retractionStep = step
            }
        }
        #expect(sawDetection, "the pre-spawn loop must be detected as a bounded cycle")
        #expect(sawRetraction, "crossing highwayMaxHeads must retract the detection")
        #expect(retractionStep > detectionStep)
        #expect(simulator.heads.count > 1)
        #expect(simulator.detectorReadout?.highwayActive == false)
    }

    /// Q19's flagship: the 2-vant Langton colony's twin highways are both
    /// detected, one per head, with opposite drifts (the pair is centrally
    /// symmetric, so the trajectories are 180° twins).
    @Test func colonyTwinHighwaysDetectedPerHead() throws {
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(2, 0), direction: .south, state: 1),
        ]
        let simulator = try Simulator(rule: ruleString("RL"), heads: heads)
        simulator.attachDetectors(.standard)
        let all = events(of: simulator, upTo: 12_000)
        var detections: [UInt32: (period: Int, drift: CellCoord)] = [:]
        for event in all {
            if case .highwayDetected(_, let period, let drift, let head) = event,
                let head
            {
                detections[head] = (period, drift)
            }
        }
        let head0 = try #require(detections[0], "head 0's highway detected")
        let head1 = try #require(detections[1], "head 1's highway detected")
        #expect(head0.period == 104)
        #expect(head1.period == 104)
        #expect(abs(head0.drift.x) == 2 && abs(head0.drift.y) == 2)
        #expect(head0.drift.x == -head1.drift.x && head0.drift.y == -head1.drift.y)
        let readout = try #require(simulator.detectorReadout)
        #expect(readout.highways.count == 2, "both detections live in the readout")
        #expect(readout.highwayActive)
    }

    /// Multi→single adoption: two independent counting loops, one seeded to
    /// halt after its cycle is detected. The halted head's detection
    /// retracts with its id; the survivor's detection persists across the
    /// drop to the single-head fast path.
    @Test func survivorKeepsDetectionWhenTwinHalts() throws {
        let rule = try countingLoopRule(symbols: 38, finale: .halt)
        var cells: [CellCoord: UInt8] = [:]
        // Head 1's loop cells start at 10: it halts ~40 loops earlier.
        for loopCell in [cell(100, 0), cell(101, 0), cell(101, -1), cell(100, -1)] {
            cells[loopCell] = 10
        }
        let heads = [
            Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
            Head(id: 1, position: cell(100, 0), direction: .north, state: 1),
        ]
        let simulator = try Simulator(rule: rule, cells: cells, heads: heads)
        simulator.attachDetectors(.standard)
        let all = events(of: simulator, upTo: 130, stepping: 1)
        var brokenHeads: [UInt32?] = []
        var brokenSteps: [UInt64] = []
        var haltedIDs: [UInt32] = []
        var haltSteps: [UInt64] = []
        for event in all {
            if case .boundedCycleBroken(let step, _, let head) = event {
                brokenHeads.append(head)
                brokenSteps.append(step)
            }
            if case .headHalted(let id, let step, _) = event {
                haltedIDs.append(id)
                haltSteps.append(step)
            }
        }
        #expect(haltedIDs == [1], "the seeded head halts first")
        #expect(brokenHeads == [1], "only the halted head's detection retracts")
        // F021: the retraction carries the halt's own step (109), not the
        // step before it — the log row and run-to-event agree.
        #expect(haltSteps == [109] && brokenSteps == [109], "\(haltSteps) \(brokenSteps)")
        #expect(simulator.heads.map(\.id) == [0])
        let readout = try #require(simulator.detectorReadout)
        let survivor = try #require(
            readout.highways.first, "the survivor's detection persists")
        #expect(readout.highways.count == 1)
        #expect(survivor.head == 0)
        #expect(survivor.readout.period == 4)
        #expect(readout.highwayActive)
    }

    /// Cap crossing: sixteen detected loops spawn simultaneously past
    /// `highwayMaxHeads` — every detection retracts once (with its head id)
    /// and the detector suspends.
    @Test func capCrossingRetractsEveryDetection() throws {
        let rule = try countingLoopRule(
            symbols: 40,
            finale: .turn(.right, write: 39, next: 1, spawn: SpawnSpec(turn: .forward, state: 1)))
        var cells: [CellCoord: UInt8] = [:]
        var heads: [Head] = []
        for i in 0..<16 {
            let x = Int32(i * 100)
            for loopCell in [cell(x, 0), cell(x + 1, 0), cell(x + 1, -1), cell(x, -1)] {
                cells[loopCell] = 10
            }
            heads.append(Head(id: UInt32(i), position: cell(x, 0), direction: .north, state: 1))
        }
        let simulator = try Simulator(rule: rule, cells: cells, heads: heads)
        simulator.attachDetectors(.standard)
        let all = events(of: simulator, upTo: 130, stepping: 1)
        var detectedHeads: Set<UInt32?> = []
        var brokenHeads: [UInt32?] = []
        for event in all {
            if case .boundedCycleDetected(_, _, let head) = event { detectedHeads.insert(head) }
            if case .boundedCycleBroken(_, _, let head) = event { brokenHeads.append(head) }
        }
        #expect(detectedHeads.count == 16, "all sixteen loops detected per head")
        #expect(brokenHeads.count == 16, "every detection retracts exactly once at the cap")
        #expect(Set(brokenHeads).count == 16)
        // F021: the cap crossing and a halt stamp their retractions alike —
        // with the step whose head-set change caused them.
        let brokenSteps = Set(all.compactMap { event -> UInt64? in
            if case .boundedCycleBroken(let step, _, _) = event { return step }
            return nil
        })
        #expect(brokenSteps.count == 1, "one crossing step: \(brokenSteps)")
        #expect(simulator.heads.count > 16)
        let readout = try #require(simulator.detectorReadout)
        #expect(readout.highways.isEmpty)
        #expect(readout.highwayActive == false, "suspended above highwayMaxHeads")
    }

    /// Rewind over a spawn reuses head ids (undo rewinds nextHeadID); the
    /// per-head layer must not resurrect stale state — after back+forward,
    /// detector state matches a straight run exactly.
    @Test func rewindOverSpawnLeavesNoStaleDetectorState() throws {
        let rule = try countingLoopRule(
            symbols: 40,
            finale: .turn(.right, write: 39, next: 1, spawn: SpawnSpec(turn: .forward, state: 1)))
        let simulator = try Simulator(rule: rule, headCap: 8)
        simulator.attachDetectors(.standard)
        simulator.step(200)
        _ = simulator.drainEvents()
        #expect(simulator.heads.count > 1, "the run spawned")
        simulator.stepBack(100)
        simulator.step(100)
        _ = simulator.drainEvents()

        let straight = try Simulator(rule: rule, headCap: 8)
        straight.attachDetectors(.standard)
        straight.step(200)
        _ = straight.drainEvents()
        #expect(simulator.digest() == straight.digest())
        // Structural equivalence, not byte equality: the rewound run
        // legitimately re-detects at a later aligned scan (its rings were
        // dropped at rewind), so detection steps — and the announced head,
        // if a spawn preceded the re-detection — may differ. What must
        // match: which periods are live, and the active/suspended state.
        let rewound = try #require(simulator.detectorReadout)
        let reference = try #require(straight.detectorReadout)
        #expect(
            rewound.highways.map(\.readout.period).sorted()
                == reference.highways.map(\.readout.period).sorted())
        #expect(rewound.highwayActive == reference.highwayActive)
    }

    // MARK: Re-detection backoff (Q20)

    /// Straight runs along a growing structure's edges satisfy §4.5's
    /// pose-periodicity honestly for a few hundred steps at a time; without
    /// backoff the LRRRRRLLR square-filler announced 472 highway detect/
    /// broken pairs and the RRLLLRLLLRRR triangle 724 in 10⁶ steps, and a
    /// per-period-only backoff was evaded via multiples (4, 8, 12, …: 177
    /// and 149). With the divisor-aware backoff the count is logarithmic
    /// in the structure's size (15 and 5). Both bounds matter: the upper
    /// bound catches chatter returning, the lower bound and the pinned
    /// re-announcement catch a backoff that mutes a period permanently.
    @Test func straightRunChatterBacksOff() {
        // Full scale in release (the counts above are per 10⁶ steps);
        // debug runs the first 300k (7 / 4 detections there).
        #if DEBUG
            let budget: UInt64 = 300_000
            let squareBounds = 5...12, triangleBounds = 3...8
        #else
            let budget: UInt64 = 1_000_000
            let squareBounds = 10...24, triangleBounds = 3...12
        #endif
        let square = makeSimulator(ruleString("LRRRRRLLR"))
        let squareDetections = events(of: square, upTo: budget).compactMap { event -> (UInt64, Int)? in
            if case .highwayDetected(let step, let period, _, _) = event { return (step, period) }
            return nil
        }
        #expect(squareBounds.contains(squareDetections.count), "got \(squareDetections.count)")
        // The first period-4 run announces at 30,720 and is retracted at
        // 31,744; the next run that outlasts the doubled window announces
        // again at 39,936 — re-detection is delayed, never lost.
        #expect(squareDetections.first.map { $0 == (30_720, 4) } == true)
        #expect(squareDetections.contains { $0 == (39_936, 4) })

        let triangle = makeSimulator(ruleString("RRLLLRLLLRRR"))
        let triangleDetections = events(of: triangle, upTo: budget).filter {
            if case .highwayDetected = $0 { return true }
            return false
        }
        #expect(triangleBounds.contains(triangleDetections.count), "got \(triangleDetections.count)")

        // Wikipedia's "convoluted highway" is a genuine one: period 1,968,
        // drift (−16, 0), announced once and never retracted.
        let convoluted = makeSimulator(ruleString("LLRRRLRLRLLR"))
        let convolutedEvents = events(of: convoluted, upTo: 200_000)
        let detections = convolutedEvents.compactMap { event -> (UInt64, Int, CellCoord)? in
            if case .highwayDetected(let step, let period, let drift, _) = event {
                return (step, period, drift)
            }
            return nil
        }
        #expect(detections.count == 1)
        #expect(detections.first?.0 == 35_840)
        #expect(detections.first?.1 == 1_968)
        #expect(detections.first?.2 == CellCoord(x: -16, y: 0))
        #expect(
            !convolutedEvents.contains {
                if case .highwayBroken = $0 { return true }
                return false
            })
    }

    /// On a torus the pose ring holds wrapped coordinates, so before the
    /// modular comparison every edge crossing broke the detection (and,
    /// under Q20, each break would have backed the highway off until it
    /// was never announced again — adversarial review finding). Now RL's
    /// highway on a long thin torus is announced once and kept across
    /// every wrap.
    @Test func torusHighwaySurvivesWraps() throws {
        let simulator = try Simulator(
            rule: ruleString("RL"), topology: .torus(width: 8192, height: 128))
        simulator.attachDetectors(.standard)
        let all = events(of: simulator, upTo: 120_000, stepping: 1024)
        let detections = all.compactMap { event -> (UInt64, Int)? in
            if case .highwayDetected(let step, let period, _, _) = event { return (step, period) }
            return nil
        }
        #expect(detections.count == 1)
        #expect(detections.first.map { $0 == (11_264, 104) } == true)
        #expect(
            !all.contains {
                if case .highwayBroken = $0 { return true }
                return false
            }, "a wrap is not a break")
        let readout = try #require(simulator.detectorReadout)
        #expect(readout.highways.map(\.readout.period) == [104])
        // Evidence the modular path was exercised: drift (−2, −2) per 104
        // steps puts the plane run near x ≈ −2,130 by now, so a wrapped
        // head must sit in the torus's upper half (it is at (6046, 52)).
        #expect(simulator.heads[0].position.x > 4096, "the head wrapped horizontally")
    }

    /// A genuine highway whose period divides the 1,024-step scan cadence is
    /// scanned at ONE phase forever. If that phase sits ≥ 65 poses into a
    /// straight run of its cycle, period 1 passes the base window at every
    /// scan — and once period 1 has a retraction (any earlier straight-run
    /// chatter) it fails its backoff there. The first Q20 cut then skipped
    /// every multiple of a backoff-blocked period, i.e. everything, and the
    /// highway was never announced (adversarial review, round 3). The
    /// "worm": state 1 walks east over a 126-cell body of 1s and lays two
    /// cells, state 2 walks back, states 3/6 erase two at the west end — a
    /// period-256 highway, drift (2, 0), with a 126-step straight run in
    /// each direction; state 4 is a northward preamble over blanks (the
    /// period-1 chatter). Preamble 4,241 puts every aligned scan 110 poses
    /// into the eastward run.
    @Test func phaseLockedHighwayWithBlockedDivisorIsStillAnnounced() throws {
        let worm = try MachineRule(
            stateCount: 6, symbolCount: 2,
            table: [
                .turn(.forward, write: 1, next: 5), .turn(.forward, write: 1, next: 1),
                .turn(.back, write: 0, next: 3), .turn(.forward, write: 1, next: 2),
                .turn(.forward, write: 0, next: 3), .turn(.forward, write: 0, next: 6),
                .turn(.forward, write: 0, next: 4), .turn(.right, write: 0, next: 1),
                .turn(.back, write: 1, next: 2), .turn(.back, write: 1, next: 2),
                .turn(.forward, write: 0, next: 6), .turn(.forward, write: 0, next: 1),
            ])
        var cells: [CellCoord: UInt8] = [:]
        for x in Int32(0)..<126 { cells[CellCoord(x: x, y: 0)] = 1 }
        let simulator = try Simulator(
            rule: worm, cells: cells,
            heads: [Head(id: 0, position: CellCoord(x: 0, y: -4241), direction: .north, state: 4)])
        simulator.attachDetectors(.standard)
        let all = events(of: simulator, upTo: 60_000, stepping: 1024)
        let highways = all.compactMap { event -> (UInt64, Int, CellCoord)? in
            if case .highwayDetected(let step, let period, let drift, _) = event {
                return (step, period, drift)
            }
            return nil
        }
        let broken = all.compactMap { event -> (UInt64, Int)? in
            if case .highwayBroken(let step, let period, _) = event { return (step, period) }
            return nil
        }
        // The precondition: the preamble's period-1 run was announced and
        // then retracted when the worm started.
        #expect(highways.first.map { $0.1 == 1 } == true)
        #expect(broken.first.map { $0 == (5_120, 1) } == true)
        // The phase lock: at an aligned scan the head is mid-run, heading
        // east in state 1.
        let probe = try Simulator(
            rule: worm, cells: cells,
            heads: [Head(id: 0, position: CellCoord(x: 0, y: -4241), direction: .north, state: 4)])
        probe.step(8_192)
        #expect(probe.heads[0].direction == .east && probe.heads[0].state == 1)
        // The highway itself is announced (at 6,144 — the first scan with
        // its backoff window of evidence) and held.
        #expect(highways.contains { $0 == (6_144, 256, CellCoord(x: 2, y: 0)) }, "\(highways)")
        #expect(broken.count == 1, "\(broken)")
        let readout = try #require(simulator.detectorReadout)
        #expect(readout.highways.map(\.readout.period) == [256])
    }

    /// The torus drift is the canonical shortest representative of its
    /// residue class — including the degenerate sizes the World tab lets
    /// through (adversarial review round 2: a signed fold mapped 0 ↦ 1 at
    /// size 1, so trivial R's 2×2 bounded cycle on a 1-wide torus was
    /// announced as a highway with drift (1, 0); odd sizes reported (2, 0)
    /// or (−1, 0) for one motion depending on the start column).
    @Test func torusDriftIsCanonical() throws {
        for topology in [Topology.torus(width: 1, height: 8), .torus(width: 8, height: 1), .torus(width: 1, height: 1)] {
            let simulator = try Simulator(rule: ruleString("R"), topology: topology)
            simulator.attachDetectors(.standard)
            let all = events(of: simulator, upTo: 200, stepping: 32)
            let cycles = all.compactMap { event -> Int? in
                if case .boundedCycleDetected(_, let period, _) = event { return period }
                return nil
            }
            #expect(cycles == [4], "\(topology): trivial R is a bounded cycle, not a highway")
            #expect(
                !all.contains {
                    if case .highwayDetected = $0 { return true }
                    return false
                }, "\(topology)")
        }
        // F heads north forever: on a height-3 torus the drift per step is
        // (0, 1) from every start row — never the other representative (0, −2).
        for startY in Int32(0)..<3 {
            let simulator = try Simulator(
                rule: ruleString("F"),
                heads: [Head(id: 0, position: CellCoord(x: 0, y: startY), direction: .north, state: 1)],
                topology: .torus(width: 8, height: 3))
            simulator.attachDetectors(.standard)
            let drifts = events(of: simulator, upTo: 200, stepping: 32).compactMap { event -> CellCoord? in
                if case .highwayDetected(_, 1, let drift, _) = event { return drift }
                return nil
            }
            #expect(drifts == [CellCoord(x: 0, y: 1)], "start row \(startY): \(drifts)")
        }
    }

    // MARK: Growth series

    @Test func growthSeriesIsMonotoneAndSampled() {
        let simulator = makeSimulator(ruleString("RL"))
        simulator.step(10_000)
        let series = simulator.growthSeries
        #expect(series.count > 20, "geometric schedule yields dense-enough sampling")
        #expect(series.last!.step <= 10_000)
        for (a, b) in zip(series, series.dropFirst()) {
            #expect(a.step < b.step)
            #expect(a.cellsVisited <= b.cellsVisited)
            #expect(a.trackBoundingBoxArea <= b.trackBoundingBoxArea)
        }
        #expect(series.last!.cellsVisited <= simulator.stats.distinctCellsVisited)
    }

    // MARK: Step-back interaction

    /// Algebraic path (RL): the digest round-trips; the track stays a
    /// high-water mark (Q2), and once real time passes the old high-water
    /// point the detector state matches a straight run again.
    @Test func detectorsSurviveAlgebraicStepBack() {
        let simulator = makeSimulator(ruleString("RL"))
        simulator.step(600)
        _ = simulator.drainEvents()
        let digestBefore = simulator.digest()
        simulator.stepBack(300)
        simulator.step(300)
        #expect(simulator.digest() == digestBefore)
        simulator.step(400)
        _ = simulator.drainEvents()
        let straight = makeSimulator(ruleString("RL"))
        straight.step(1_000)
        _ = straight.drainEvents()
        #expect(simulator.digest() == straight.digest())
        #expect(
            simulator.stats.distinctCellsVisited == straight.stats.distinctCellsVisited)
    }

    /// Undo-ring path (Turk's spiral is not reversible): track bits are
    /// restored exactly, so the moment accumulators and visited counts must
    /// round-trip exactly too.
    @Test func detectorsSurviveUndoRingStepBack() throws {
        let spiral = try RuleText.detect("Lb1 Fa2 / Rb1 Rb1").rule
        let simulator = makeSimulator(spiral)
        simulator.step(500)
        _ = simulator.drainEvents()
        let digestBefore = simulator.digest()
        let visitedBefore = simulator.stats.distinctCellsVisited
        simulator.stepBack(250)
        simulator.step(250)
        #expect(simulator.digest() == digestBefore)
        #expect(simulator.stats.distinctCellsVisited == visitedBefore)
        // Continue past the rewind window and compare against a straight
        // run — the ring path restores track exactly, so detector symmetry
        // state must match everywhere.
        simulator.step(500)
        _ = simulator.drainEvents()
        let straight = makeSimulator(spiral)
        straight.step(1_000)
        _ = straight.drainEvents()
        #expect(simulator.digest() == straight.digest())
        #expect(
            simulator.detectorReadout!.symmetryLastHold
                == straight.detectorReadout!.symmetryLastHold)
    }

    // MARK: Acceptance D analog (pencil-scatter → highway still fires)

    @Test func scatteredLangtonStillFindsAHighway() {
        // A deterministic scatter near the start (the engine analog of
        // acceptance D's pencil scatter).
        var rng = SplitMix64(seed: 7)
        var cells: [CellCoord: UInt8] = [:]
        for _ in 0..<40 {
            cells[cell(
                Int32.random(in: -20...20, using: &rng),
                Int32.random(in: -20...20, using: &rng))] = 1
        }
        let simulator = makeSimulator(ruleString("RL"), cells: cells)
        let all = events(of: simulator, upTo: 1_000_000)
        let found = all.contains { event in
            if case .highwayDetected = event { return true }
            return false
        }
        #expect(found, "RL still builds a highway from a scattered start (Stewart 1994)")
    }

    // MARK: Pencil edits (Q15)

    @Test func editedCellsMatchEquivalentInitialCondition() throws {
        let rule = ruleString("RL")
        let drawn = [
            PlacedCell(x: 2, y: 1, symbol: 1),
            PlacedCell(x: -3, y: 4, symbol: 1),
            PlacedCell(x: 0, y: -2, symbol: 1),
        ]
        let edited = try Simulator(rule: rule)
        try edited.editCells(drawn.map { (CellCoord(x: $0.x, y: $0.y), $0.symbol) })
        let seeded = try Simulator(
            rule: rule,
            initialCondition: InitialCondition(components: [.cells(drawn)]))
        edited.step(50_000)
        seeded.step(50_000)
        #expect(edited.digest() == seeded.digest())
    }

    // MARK: Run to next event (§6.3)

    /// F005: attaching detectors to a world whose track box spans both axes
    /// (two placed heads at opposite corners) samples a saturated area
    /// instead of trapping.
    @Test func growthSamplingSurvivesAFullRangeBoundingBox() throws {
        let heads = [
            Head(id: 0, position: CellCoord(x: .min, y: .min), direction: .north, state: 1),
            Head(id: 1, position: CellCoord(x: .max, y: .max), direction: .north, state: 1),
        ]
        let simulator = try Simulator(rule: ruleString("RL"), heads: heads)
        simulator.attachDetectors(.standard)
        simulator.step(5)
        #expect(simulator.growthSeries.last?.trackBoundingBoxArea == Int.max)
    }

    /// F278: the symmetry scan's mirror map works in Int64 and treats an
    /// unrepresentable mirror as "not on the track".
    @Test(arguments: [Int32(1) << 30, Int32.max - 4])
    func farFromOriginTracksDoNotTrapTheSymmetryScan(x: Int32) throws {
        let simulator = try Simulator(
            rule: ruleString("FF"),
            heads: [Head(id: 0, position: CellCoord(x: x, y: 0), direction: .north, state: 1)])
        simulator.attachDetectors(.standard)
        simulator.step(200)
        #expect(simulator.stats.distinctCellsVisited == 201)
    }

    @Test func runToNextEventStopsAtEventStep() async throws {
        let controller = try SimulationController(
            rule: ruleString("RL"), detectors: .standard)
        let outcome = await controller.runToNextEvent()
        #expect(outcome == .found)
        // RL's first detector event is the mirror-H symmetric configuration
        // at step 48 (engine-verified; track = 22 cells).
        let step = await controller.currentStepCount
        #expect(step == 48, "run-to-event lands exactly on the event step")
        let snapshot = await controller.pullSnapshot(since: 0)
        #expect(
            snapshot.events.contains(.symmetryDetected(step: 48, kind: .mirrorHorizontal)))
    }
}
