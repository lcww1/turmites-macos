/// Axis-aligned inclusive cell rectangle (used for the track bounding box).
public struct CellRect: Hashable, Codable, Sendable {
    public var minX: Int32
    public var minY: Int32
    public var maxX: Int32
    public var maxY: Int32

    public init(minX: Int32, minY: Int32, maxX: Int32, maxY: Int32) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }

    public init(cell: CellCoord) {
        self.init(minX: cell.x, minY: cell.y, maxX: cell.x, maxY: cell.y)
    }

    public var width: Int { Int(maxX) - Int(minX) + 1 }
    public var height: Int { Int(maxY) - Int(minY) + 1 }
    /// Cells in the box, saturating at `Int.max` for a box spanning both
    /// Int32 axes (two placed heads at opposite corners — review F005).
    public var area: Int { checkedArea ?? .max }
    /// Cells in the box, or nil when the product overflows.
    public var checkedArea: Int? {
        let (area, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow ? nil : area
    }

    /// Grows the rectangle to include `cell`.
    public mutating func formUnion(_ cell: CellCoord) {
        minX = min(minX, cell.x)
        minY = min(minY, cell.y)
        maxX = max(maxX, cell.x)
        maxY = max(maxY, cell.y)
    }
}

/// Incrementally tracked run statistics — SPEC.md §4.2.
///
/// Under algebraic time reversal `trackBoundingBox` and
/// `distinctCellsVisited` are high-water marks over the run's timeline —
/// the inverse cannot un-visit cells (QUESTIONS.md Q2). The undo-ring path
/// restores `distinctCellsVisited` (and the track plane) exactly, and
/// recomputes `trackBoundingBox` from the restored plane once per step-back
/// call (Q2 as amended by the fix phase, review F036/F310: the box is
/// detector geometry — the mirror centre — not only a statistic).
public struct SimulationStats: Hashable, Codable, Sendable {
    /// Completed steps (1-based: after the first step this is 1).
    public var stepCount: UInt64 = 0
    public var liveHeadCount: Int = 0
    /// Heads removed by `H` entries, undefined entries, or a move that would
    /// leave the representable grid (`HaltCause.coordinateLimit`,
    /// QUESTIONS.md Q25). Spawns suppressed by the head cap are never
    /// counted — only actual head removals.
    public var haltedHeadCount: Int = 0
    /// Total heads ever spawned (excludes initial heads).
    public var spawnedHeadCount: Int = 0
    /// Bounding box of every cell a head has ever occupied; nil only when the
    /// simulation started with no heads.
    public var trackBoundingBox: CellRect?
    /// Count of set bits in the track bit-plane.
    public var distinctCellsVisited: Int = 0
    /// Current number of cells holding each non-blank symbol; index is the
    /// symbol value, index 0 (blank `a`) is always 0 by convention — blank
    /// cell count is not a finite quantity on the infinite grid.
    public var nonBlankCellCounts: [Int] = []

    /// Number of cells currently holding any non-blank symbol. This is the
    /// quantity OEIS A255938 counts for Langton's vant (SPEC.md §11.3).
    public var nonBlankCellCount: Int {
        // Saturating: the counts are checked against the grid on a
        // checkpoint restore, and this sum must still never trap on a
        // value the engine did not write itself (v3 review).
        nonBlankCellCounts.reduce(0) { sum, count in
            let (total, overflow) = sum.addingReportingOverflow(count)
            return overflow ? Int.max : total
        }
    }

    public init() {}
}
