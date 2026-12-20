// Pinned conventions — SPEC.md §2.5. Do not deviate:
//   Grid: cells (x, y) ∈ ℤ²; +x = East, +y = North.
//   Directions: N=0, E=1, S=2, W=3 (clockwise, identical to Turk 2025 §3).
//   Turns: t(F,R,B,L) = (0,1,2,3); d_new = (d + t) mod 4.
//   Boundary: ℤ² is stored as Int32 (§4.1). A move that would leave the
//   representable range is not a move — the head halts in place, before
//   writing, with `HaltCause.coordinateLimit` (QUESTIONS.md Q25); nothing
//   ever wraps to the far side. `movedChecked` is the boundary-aware step.
// Heading arithmetic is isolated behind these pure types so future grids
// (hex/triangular, SPEC.md §14) replace this file, not the engine.

/// A cell coordinate on the integer grid. +x = East, +y = North.
public struct CellCoord: Hashable, Codable, Sendable {
    public var x: Int32
    public var y: Int32

    public init(x: Int32, y: Int32) {
        self.x = x
        self.y = y
    }

    /// The neighbouring cell one step in `direction`. Callers must know the
    /// result is representable (inside the grid); at the Int32 edge use
    /// `movedChecked`.
    public func moved(_ direction: Direction) -> CellCoord {
        let d = direction.delta
        return CellCoord(x: x + d.dx, y: y + d.dy)
    }

    /// A Double world coordinate (a camera centre, which can be panned
    /// anywhere) narrowed to the grid, saturating at ±2³¹. Round the value
    /// first as the caller needs; the fraction is then dropped toward zero.
    public static func clampedAxis(_ value: Double) -> Int32 {
        Int32(clamping: Int(min(max(value, -0x1p40), 0x1p40)))
    }

    /// The neighbouring cell one step in `direction`, or nil when that cell
    /// is not representable — the edge of the Int32 grid (QUESTIONS.md Q25).
    public func movedChecked(_ direction: Direction) -> CellCoord? {
        let d = direction.delta
        let (nx, overflowX) = x.addingReportingOverflow(d.dx)
        let (ny, overflowY) = y.addingReportingOverflow(d.dy)
        return overflowX || overflowY ? nil : CellCoord(x: nx, y: ny)
    }
}

/// Clockwise encoding from Turk (2025, §3). N=0, E=1, S=2, W=3.
public enum Direction: UInt8, CaseIterable, Hashable, Codable, Sendable {
    case north = 0
    case east = 1
    case south = 2
    case west = 3

    /// Unit displacement: Δ(N)=(0,1), Δ(E)=(1,0), Δ(S)=(0,−1), Δ(W)=(−1,0).
    public var delta: (dx: Int32, dy: Int32) {
        switch self {
        case .north: (0, 1)
        case .east: (1, 0)
        case .south: (0, -1)
        case .west: (-1, 0)
        }
    }

    /// d_new = (d + t) mod 4. Turk 2025 §3's own worked example: turn(N,R) = E.
    public func turned(_ turn: Turn) -> Direction {
        Direction(rawValue: (rawValue &+ turn.rawValue) & 3)!
    }

    /// Inverse of `turned(_:)`: the heading that `turned(turn)` maps to self.
    public func unturned(_ turn: Turn) -> Direction {
        Direction(rawValue: (rawValue &+ 4 &- turn.rawValue) & 3)!
    }
}

/// Relative turn. Raw values t(F,R,B,L) = (0,1,2,3) (SPEC.md §2.5).
public enum Turn: UInt8, CaseIterable, Hashable, Codable, Sendable {
    case forward = 0
    case right = 1
    case back = 2
    case left = 3

    /// The single-letter form used by rule strings and table entries (§2.4).
    public var letter: Character {
        switch self {
        case .forward: "F"
        case .right: "R"
        case .back: "B"
        case .left: "L"
        }
    }

    /// Case-insensitive over the eight ASCII letters. Deliberately not a
    /// Unicode case fold: `uppercased()` of ß or the ﬁ ligature is two
    /// grapheme clusters, and building a `Character` from that trapped the
    /// codecs in Debug builds (review F042).
    public init?(letter: Character) {
        switch letter {
        case "F", "f": self = .forward
        case "R", "r": self = .right
        case "B", "b": self = .back
        case "L", "l": self = .left
        default: return nil
        }
    }
}
