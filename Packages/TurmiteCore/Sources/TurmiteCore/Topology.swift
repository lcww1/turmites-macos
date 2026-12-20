/// World topology — SPEC.md §4.1.
///
/// Torus note (surfaced in UI + chapter content later): a finite grid has
/// finitely many configurations, so every deterministic run on a torus is
/// eventually periodic (Poincaré recurrence — Wolfram 1983 §IV).
public enum Topology: Hashable, Codable, Sendable {
    case infinite
    case torus(width: Int, height: Int)

    /// Canonicalises a coordinate into the world. On the torus, positions
    /// live in [0, width) × [0, height).
    public func wrap(_ p: CellCoord) -> CellCoord {
        switch self {
        case .infinite:
            return p
        case .torus(let w, let h):
            return CellCoord(
                x: Int32(mod(Int(p.x), w)),
                y: Int32(mod(Int(p.y), h)))
        }
    }

    /// When more than one source cell wraps to the same location, the
    /// last non-blank in reading order wins (north to south, west to east).
    func canonicalCells(_ cells: [CellCoord: UInt8]) -> [CellCoord: UInt8] {
        guard case .torus = self, cells.keys.contains(where: { wrap($0) != $0 }) else { return cells }
        var result: [CellCoord: UInt8] = [:]
        for (position, symbol) in cells.sorted(by: {
            $0.key.y != $1.key.y ? $0.key.y > $1.key.y : $0.key.x < $1.key.x
        }) where symbol != 0 {
            result[wrap(position)] = symbol
        }
        return result
    }

    /// Overflow-proof: a hand-edited document can carry any Int, and the
    /// validator must fail closed, never trap inside its own bound check
    /// (review F266/F286).
    public var isValid: Bool {
        switch self {
        case .infinite:
            return true
        case .torus(let w, let h):
            guard w >= 1, h >= 1 else { return false }
            let (area, overflow) = w.multipliedReportingOverflow(by: h)
            return !overflow && area <= 1 << 28
        }
    }
}

/// True mathematical modulo (result in [0, m) for m > 0).
@inlinable
func mod(_ v: Int, _ m: Int) -> Int {
    let r = v % m
    return r >= 0 ? r : r + m
}
