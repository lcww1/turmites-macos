import Foundation
import Testing
import TurmiteCore

/// Gated diagnostic (not an assertion suite): scans a rule for symmetric
/// track configurations — the §4.5 symmetry detector's naïve ancestor —
/// so preset landmark chips can carry engine-verified steps.
///
///     TURMITE_SCAN_SYMMETRY="(B)RL:2000" swift test --filter SymmetryScan
///     TURMITE_SCAN_HOME="RRF:2000" swift test --filter SymmetryScan
@Suite struct SymmetryScanDiagnostics {
    @Test func scanSymmetryIfRequested() throws {
        guard let spec = ProcessInfo.processInfo.environment["TURMITE_SCAN_SYMMETRY"]
        else { return }
        let parts = spec.split(separator: ":")
        let rule = try RuleText.detect(String(parts[0])).rule
        let maxStep = Int(parts.count > 1 ? String(parts[1]) : "2000") ?? 2_000
        var sim = ReferenceSimulator(rule: rule)
        for step in 1...maxStep {
            sim.step(1)
            guard sim.track.count >= 20 else { continue }
            let kinds = symmetries(track: sim.track, grid: sim.grid)
            if !kinds.isEmpty {
                print("SYM \(parts[0]) @ \(step): \(kinds.joined(separator: ",")) track=\(sim.track.count)")
            }
        }
    }

    @Test func scanHomeVisitsIfRequested() throws {
        guard let spec = ProcessInfo.processInfo.environment["TURMITE_SCAN_HOME"]
        else { return }
        let parts = spec.split(separator: ":")
        let rule = try RuleText.detect(String(parts[0])).rule
        let maxStep = Int(parts.count > 1 ? String(parts[1]) : "2000") ?? 2_000
        var sim = ReferenceSimulator(rule: rule)
        var count = 0
        for step in 1...maxStep {
            sim.step(1)
            if sim.heads.first?.position == CellCoord(x: 0, y: 0) {
                count += 1
                print("HOME \(parts[0]) visit #\(count) @ \(step)")
            }
        }
    }

    /// Symmetries of the track-with-symbols about the track bbox centre
    /// (GPST's definition; §4.5's kinds: mirror-V/H, both diagonals, central).
    private func symmetries(track: Set<CellCoord>, grid: [CellCoord: UInt8]) -> [String] {
        guard let first = track.first else { return [] }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for c in track {
            minX = min(minX, c.x); maxX = max(maxX, c.x)
            minY = min(minY, c.y); maxY = max(maxY, c.y)
        }
        let sx = minX + maxX
        let sy = minY + maxY

        func holds(_ map: (CellCoord) -> CellCoord) -> Bool {
            track.allSatisfy { c in
                let m = map(c)
                return track.contains(m) && grid[c] == grid[m]
            }
        }

        var kinds: [String] = []
        if holds({ CellCoord(x: sx - $0.x, y: $0.y) }) { kinds.append("mirror-V") }
        if holds({ CellCoord(x: $0.x, y: sy - $0.y) }) { kinds.append("mirror-H") }
        if holds({ CellCoord(x: sx - $0.x, y: sy - $0.y) }) { kinds.append("central") }
        if (sx - sy).isMultiple(of: 2) {
            let d = (sx - sy) / 2
            if holds({ CellCoord(x: d + $0.y, y: $0.x - d) }) { kinds.append("diag") }
        }
        if (sx + sy).isMultiple(of: 2) {
            let s = (sx + sy) / 2
            if holds({ CellCoord(x: s - $0.y, y: s - $0.x) }) { kinds.append("antidiag") }
        }
        return kinds
    }
}
