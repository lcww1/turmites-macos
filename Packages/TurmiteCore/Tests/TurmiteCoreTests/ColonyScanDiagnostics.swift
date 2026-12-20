import Foundation
import Testing
@_spi(Testing) import TurmiteCore

/// Gated diagnostic (not an assertion suite): explores multi-vant initial
/// configurations for the M5 Langton colony presets — the paper gives
/// plates, not coordinates, and our pinned semantics differ from Langton's
/// CA-embedded vants (SPEC §8 ch. 9 note), so the arrangements are chosen
/// empirically for the plate behaviours: an expanding "circular" trail from
/// a centrally symmetric pair (Plate 10), and a symmetric meander with
/// outbound arms from a 4-fold-symmetric octet (Plate 11).
///
///     TURMITE_SCAN_COLONY=1 swift test -c release --filter ColonyScan
@Suite struct ColonyScanDiagnostics {
    @Test func scanColoniesIfRequested() throws {
        guard ProcessInfo.processInfo.environment["TURMITE_SCAN_COLONY"] != nil
        else { return }
        let rl = ruleString("RL")

        // Two-vant candidates: centrally symmetric pairs (rotation by 180°
        // about a lattice-compatible centre keeps the evolution symmetric).
        for gap in [1, 2, 3, 4, 6, 8] {
            let heads = [
                Head(id: 0, position: cell(0, 0), direction: .north, state: 1),
                Head(id: 1, position: cell(Int32(gap), 0), direction: .south, state: 1),
            ]
            report("pair gap \(gap)", rule: rl, heads: heads, checkpoints: [500, 2_000, 10_000, 50_000])
        }

        // Eight-vant candidates: a base pair plus its three 90° rotations.
        for (name, base) in eightVantBases() {
            var heads: [Head] = []
            var id: UInt32 = 0
            for (position, direction) in base {
                var p = position
                var d = direction
                for _ in 0..<4 {
                    heads.append(Head(id: id, position: p, direction: d, state: 1))
                    id += 1
                    // Rotate 90° clockwise about the grid point (0, 0):
                    // cell centre (x+.5, y+.5) → (y+.5, −x−.5) ⇒ cell (y, −x−1).
                    p = cell(p.y, -p.x - 1)
                    d = Direction(rawValue: (d.rawValue &+ 1) & 3)!
                }
            }
            report("octet \(name)", rule: rl, heads: heads, checkpoints: [500, 2_000, 10_000, 50_000])
        }
    }

    private func eightVantBases() -> [(String, [(CellCoord, Direction)])] {
        [
            ("r2-adjacent", [(cell(2, 0), .north), (cell(2, -1), .north)]),
            ("r3-adjacent", [(cell(3, 0), .north), (cell(3, -1), .north)]),
            ("r4-spread", [(cell(4, 0), .north), (cell(4, -1), .south)]),
            ("r2-tangent", [(cell(2, 0), .north), (cell(0, 2), .north)]),
            ("r5-out", [(cell(5, 0), .east), (cell(5, -1), .east)]),
        ]
    }

    private func report(_ name: String, rule: MachineRule, heads: [Head], checkpoints: [Int]) {
        let simulator = try! Simulator(rule: rule, heads: heads)
        simulator.attachDetectors(.standard)
        var previous = 0
        for checkpoint in checkpoints {
            simulator.step(checkpoint - previous)
            previous = checkpoint
            let stats = simulator.stats
            let bbox = stats.trackBoundingBox!
            print(
                "COLONY \(name) @\(checkpoint): visited \(stats.distinctCellsVisited) bbox \(bbox.width)×\(bbox.height) nonblank \(stats.nonBlankCellCount) heads \(stats.liveHeadCount)"
            )
            if bbox.width <= 72, bbox.height <= 48 {
                dump(simulator, bbox: bbox)
            }
        }
        _ = simulator.drainEvents()
        print("")
    }

    private func dump(_ simulator: Simulator, bbox: CellRect) {
        var headCells: Set<CellCoord> = []
        for head in simulator.heads { headCells.insert(head.position) }
        for y in stride(from: bbox.maxY, through: bbox.minY, by: -1) {
            var line = ""
            for x in bbox.minX...bbox.maxX {
                let c = CellCoord(x: x, y: y)
                if headCells.contains(c) {
                    line += "@"
                } else {
                    line += simulator.symbol(at: c) == 0 ? "." : "#"
                }
            }
            print(line)
        }
    }
}
