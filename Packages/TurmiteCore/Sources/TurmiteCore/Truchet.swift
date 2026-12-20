import Foundation

// Truchet view support — SPEC.md §5.2, GPST 1995 §3–4: the picture that
// made the 1995 proof possible. Available for {L,R}-only rule-string vants.
//
// Geometry, derived from the pinned conventions (§2.5) and verified by the
// contour test: the ant enters a cell across the edge opposite its heading,
// turns by w[symbol], and leaves across the edge of its new heading. On the
// h/v chessboard (GPST §3: cells are only ever entered moving horizontally
// or vertically according to (x+y) parity), the arc pair a cell draws is
// therefore a function of (its symbol's turn letter, its parity class):
//
//   v-cell (entered vertically):   L → orientation A, R → orientation B
//   h-cell (entered horizontally): L → orientation B, R → orientation A
//
// where orientation A draws the arc pair {N–E, S–W} (centres at the NE and
// SW corners) and B draws {N–W, S–E}. The class of the home cell is fixed
// by the initial heading (GPST §3): a vertical start heading makes home a
// v-cell.
//
// Topology (fix phase, review F282/F283): the chessboard is a parity
// partition, which a torus seam preserves only when the side it wraps is
// even — on an odd side a crossing flips (x + y) parity while the ant's
// entry axis flips too, so the drawn arcs contradict the path. The view
// therefore exists on the plane and on even-sided tori only, and the
// contour walks wrapped cells with a new strand at every seam crossing.

/// Derived Truchet parameters for a rule + start pose.
public struct TruchetSupport: Hashable, Sendable {
    /// Bit k set ⇔ symbol k turns Left, for the 64 symbols the mask holds —
    /// `init` returns nil for a longer string (review F058: a 70-letter
    /// string silently drew symbol 64 with symbol 0's arcs, and the shader
    /// carries the same 64 bits — review F166).
    public let leftMask: UInt64
    public static let maxSymbols = 64
    /// (x + y) & 1 == parityPhase ⇔ the cell is a v-cell.
    public let parityPhase: UInt8

    /// nil unless the rule is a rule-string vant using only L and R
    /// (including the transient prefix — F/B anywhere disqualifies, §5.2)
    /// and the world preserves the parity chessboard: the plane, or a torus
    /// with both sides even. The home cell is classified by its wrapped
    /// position, so the shader and the contour agree for a head typed
    /// outside [0, w) × [0, h).
    public init?(rule: MachineRule, initialHead: Head, topology: Topology = .infinite) {
        guard let (turns, _) = rule.ruleStringForm,
            turns.count <= Self.maxSymbols,
            turns.allSatisfy({ $0 == .left || $0 == .right })
        else { return nil }
        if case .torus(let w, let h) = topology, !(w % 2 == 0 && h % 2 == 0) {
            return nil
        }
        var mask: UInt64 = 0
        for (i, turn) in turns.enumerated() where turn == .left {
            mask |= 1 << UInt64(i)
        }
        leftMask = mask
        let home = topology.wrap(initialHead.position)
        let homeParity = UInt8((home.x ^ home.y) & 1)
        let vertical = initialHead.direction == .north || initialHead.direction == .south
        parityPhase = vertical ? homeParity : homeParity ^ 1
    }

    /// True when the cell draws orientation A (arcs {N–E, S–W}).
    @inline(__always)
    public func orientationA(symbol: UInt8, x: Int32, y: Int32) -> Bool {
        let isLeft = leftMask >> UInt64(symbol & 63) & 1 == 1
        let isV = UInt8((x ^ y) & 1) == parityPhase
        return isLeft == isV
    }

    /// A one-based even state corresponds to an odd zero-based symbol.
    /// Draw a diagonal for each such hot cell (GPST 1995, §4).
    @inline(__always)
    public static func isHot(symbol: UInt8) -> Bool {
        symbol & 1 == 1
    }
}

/// A principal-contour polyline (§5.2's overlay, GPST Fig. 9): the closed
/// Truchet curve through the home cell, computed while paused.
public struct TruchetContour: Sendable {
    /// World-space points tracing the contour (arc-sampled). On the plane
    /// the curve is one strand and closed — the last point returns to the
    /// first. On a torus the points are wrapped into the grid and a new
    /// strand begins at every seam crossing (`seamBreaks`); the curve still
    /// closes on the torus when `isClosed`.
    public let points: [SIMD2<Double>]
    /// Indices into `points` at which a new strand starts (empty on the
    /// plane): draw each strand as its own subpath (review F283).
    public let seamBreaks: [Int]
    public let arcCount: Int
    /// True when the walk hit `maxArcs` before closing.
    public let truncated: Bool
    /// True when the walk returned to its starting cell and entry edge —
    /// the curve is closed (on a torus, closed on the torus).
    public var isClosed: Bool { !truncated }
}

extension Simulator {
    /// Walks the Truchet contour through the run's home cell on the current
    /// grid (§5.2: computed on demand while paused). nil when the rule has
    /// no Truchet form. Two distinct contours pass through every cell (one
    /// per arc of its tile); both are walked and the longer is returned —
    /// GPST's principal-contour figures show the large loop.
    public func truchetContour(maxArcs: Int = 1 << 16) -> TruchetContour? {
        let home = initialFirstHead ?? .initial
        guard TruchetSupport(rule: rule, initialHead: home, topology: topology) != nil else {
            return nil
        }
        // The home cell's two arcs are hit by opposite entry edges (each
        // arc pair joins one N/S edge with one E/W edge).
        let south = Direction(rawValue: (home.direction.rawValue &+ 2) & 3)!
        let a = walkContour(from: south, maxArcs: maxArcs)
        let b = walkContour(from: home.direction, maxArcs: maxArcs)
        switch (a, b) {
        case (nil, let only), (let only, nil): return only
        case (let a?, let b?): return a.arcCount >= b.arcCount ? a : b
        }
    }

    private func walkContour(from startEntry: Direction, maxArcs: Int) -> TruchetContour? {
        let home = initialFirstHead ?? .initial
        guard let support = TruchetSupport(rule: rule, initialHead: home, topology: topology)
        else { return nil }

        // Edges are Directions (the edge on that side of the cell).
        // Orientation A joins N↔E and S↔W; B joins N↔W and S↔E.
        func exitEdge(orientationA: Bool, entry: Direction) -> Direction {
            switch (orientationA, entry) {
            case (true, .north): .east
            case (true, .east): .north
            case (true, .south): .west
            case (true, .west): .south
            case (false, .north): .west
            case (false, .west): .north
            case (false, .south): .east
            case (false, .east): .south
            }
        }

        func midpoint(cell: CellCoord, edge: Direction) -> SIMD2<Double> {
            let x = Double(cell.x)
            let y = Double(cell.y)
            return switch edge {
            case .north: SIMD2(x + 0.5, y + 1)
            case .east: SIMD2(x + 1, y + 0.5)
            case .south: SIMD2(x + 0.5, y)
            case .west: SIMD2(x, y + 0.5)
            }
        }

        /// The corner both arc endpoints share (the arc's centre).
        func arcCentre(cell: CellCoord, entry: Direction, exit: Direction) -> SIMD2<Double> {
            let x = Double(cell.x)
            let y = Double(cell.y)
            let edges: Set<Direction> = [entry, exit]
            if edges == [.north, .east] { return SIMD2(x + 1, y + 1) }
            if edges == [.south, .west] { return SIMD2(x, y) }
            if edges == [.north, .west] { return SIMD2(x, y + 1) }
            return SIMD2(x + 1, y)
        }

        let startCell = home.position
        var cell = startCell
        var entry = startEntry
        var points: [SIMD2<Double>] = [midpoint(cell: cell, edge: entry)]
        var seamBreaks: [Int] = []
        var arcs = 0
        var truncated = false

        while arcs < maxArcs {
            let symbol = readSymbolRaw(cell.x, cell.y)
            let a = support.orientationA(symbol: symbol, x: cell.x, y: cell.y)
            let exit = exitEdge(orientationA: a, entry: entry)
            let from = midpoint(cell: cell, edge: entry)
            let to = midpoint(cell: cell, edge: exit)
            let centre = arcCentre(cell: cell, entry: entry, exit: exit)

            // Sample the quarter arc from `from` to `to` about `centre`.
            let a0 = (from - centre)
            let a1 = (to - centre)
            let angle0 = Foundation.atan2(a0.y, a0.x)
            var angle1 = Foundation.atan2(a1.y, a1.x)
            if angle1 - angle0 > .pi { angle1 -= 2 * .pi }
            if angle0 - angle1 > .pi { angle1 += 2 * .pi }
            let samples = 6
            for i in 1...samples {
                let t = Double(i) / Double(samples)
                let angle = angle0 + (angle1 - angle0) * t
                points.append(
                    centre + SIMD2(Foundation.cos(angle), Foundation.sin(angle)) * 0.5)
            }
            arcs += 1

            var next = cell
            switch exit {
            case .north: next.y += 1
            case .east: next.x += 1
            case .south: next.y -= 1
            case .west: next.x -= 1
            }
            let wrapped = topology.wrap(next)
            cell = wrapped
            entry = Direction(rawValue: (exit.rawValue &+ 2) & 3)!
            if cell == startCell, entry == startEntry {
                break
            }
            if wrapped != next {
                // A seam crossing: the next arc starts a new strand at the
                // wrapped cell's entry edge (review F283 — one continuous
                // polyline drew a stroke clear across the world).
                seamBreaks.append(points.count)
                points.append(midpoint(cell: cell, edge: entry))
            }
        }
        if arcs == maxArcs, !(cell == startCell && entry == startEntry) {
            truncated = true
        }
        return TruchetContour(
            points: points, seamBreaks: seamBreaks, arcCount: arcs, truncated: truncated)
    }
}
