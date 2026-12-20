// Wolfram-style measures — SPEC.md §4.5, from Wolfram 1983:
//
// * Block entropy (p. 625): Shannon entropy per cell over the track
//   bounding-box region, for 1×1 cells and 2×2 patches — S_b =
//   −(1/b)·Σᵢ pᵢ log₂ pᵢ with b the block's cell count, reported in
//   bits per cell.
// * Box dimension (Wolfram 1983, p. 616). Estimate D from N(a) ~ a⁻ᴰ
//   by counting grid-aligned boxes of dyadic sizes 1…64 over the track
//   (boxes of side a are aligned to multiples of a; alignment is a
//   convention the estimate is robust to, and grid alignment lets each
//   64×64 tile fold independently). Least-squares slope on the log-log
//   points; the fit range is reported with the estimate.
//
// Both are estimates on finite patterns, computed on demand (§4.5: "on
// demand or at coarse cadence") — nothing here runs during stepping.

import Foundation

/// Block-entropy readout (§4.5). Values in bits per cell.
public struct BlockEntropyReadout: Hashable, Codable, Sendable {
    /// S₁: entropy of single-cell symbols over the track bounding box.
    public let cellEntropy: Double
    /// S₂ₓ₂: entropy of 2×2 patches over the same region, normalised by the
    /// 4 cells per patch.
    public let patchEntropy: Double
    /// Cells in the region (the track bounding box).
    public let regionArea: Int
}

/// One box-counting level: N(side) boxes of the given side contain track.
public struct BoxCount: Hashable, Codable, Sendable {
    public let side: Int
    public let count: Int

    public init(side: Int, count: Int) {
        self.side = side
        self.count = count
    }
}

/// Box-counting dimension estimate (§4.5).
public struct BoxDimensionReadout: Hashable, Codable, Sendable {
    /// The least-squares slope D of log N(a) against log(1/a).
    public let dimension: Double
    public let counts: [BoxCount]
    /// Human-readable fit range, e.g. "dyadic boxes 1–64 (7 sizes)".
    public let fitRange: String
}

/// Count each symbol, including blanks, in a square of side 2r+1.
/// The radius-10 example follows Propp's ant 5 experiment (Gale 1998, p. 94).
public struct WindowCensus: Hashable, Codable, Sendable {
    public let centre: CellCoord
    public let radius: Int
    /// One entry per symbol of the rule, index = symbol value.
    public let counts: [Int]
    public var side: Int { 2 * radius + 1 }
    public var cellCount: Int { side * side }
    /// Each symbol's share of the window, 0…1.
    public var shares: [Double] {
        let total = Double(cellCount)
        return counts.map { Double($0) / total }
    }
}

extension Simulator {
    /// Largest window radius the census accepts (257² cells — a few
    /// hundred microseconds of reads; the probe refreshes while running).
    public static let windowCensusMaxRadius = 128

    // MARK: Window census

    /// Counts every symbol in the (2r+1)² window centred on `centre`, with
    /// `radius` clamped to 0…`windowCensusMaxRadius`. On a torus the window
    /// wraps like every other read (`symbol(at:)`), so a window larger than
    /// the torus counts some cells more than once — the readout reports
    /// positions, not distinct cells.
    public func windowCensus(centre: CellCoord, radius: Int) -> WindowCensus {
        let r = min(max(radius, 0), Self.windowCensusMaxRadius)
        var counts = [Int](repeating: 0, count: rule.symbolCount)
        // Offsets in Int, addresses wrapped: a centre within `r` of the
        // Int32 limits must neither spin forever (a wrapping `x <= maxX`
        // loop never exits when maxX == Int32.max) nor count nothing.
        for dy in -r...r {
            for dx in -r...r {
                let cell = CellCoord(x: centre.x &+ Int32(dx), y: centre.y &+ Int32(dy))
                counts[Int(symbol(at: cell))] += 1
            }
        }
        return WindowCensus(centre: centre, radius: r, counts: counts)
    }

    // MARK: Block entropy

    /// Computes §4.5's block entropies over the track bounding box, or nil
    /// when there is no track, the region is degenerate, or the world is
    /// past a valve: more than `maxTiles` regions on the plane, a track
    /// box of more than `maxCells` cells on a torus, whose cost is the
    /// box's area whatever the track (the Lab's paused refresh passes both
    /// so an on-demand measure can never hold the controller actor for
    /// seconds — review F066 and its post-batch review; Survey passes
    /// none). Cost is O(allocated cells) on the plane — a pointer walk per
    /// region with a flat histogram for rules of ≤ 16 symbols — and
    /// O(box area) on a torus.
    public func blockEntropy(maxTiles: Int = .max, maxCells: Int = .max) -> BlockEntropyReadout? {
        guard let bbox = trackBoundingBox else { return nil }
        // A box spanning both Int32 axes has no honest entropy (F005).
        guard let area = bbox.checkedArea, area > 0 else { return nil }
        switch storage {
        case .sparse: guard gridFootprint.tileCount <= maxTiles else { return nil }
        case .torus: guard area <= maxCells else { return nil }
        }

        // 1×1: symbol counts inside the bbox. Unallocated space is blank.
        var symbolCountsInBox = [Int](repeating: 0, count: rule.symbolCount)
        var nonBlankInBox = 0
        switch storage {
        case .sparse:
            forEachNonBlankCellFast { x, y, symbol in
                if x >= bbox.minX, x <= bbox.maxX, y >= bbox.minY, y <= bbox.maxY {
                    symbolCountsInBox[Int(symbol)] += 1
                    nonBlankInBox += 1
                }
            }
        case .torus(let grid):
            // The box directly: `nonBlankCells()` materialised the whole
            // grid for every call (post-batch review). Clipped to the torus
            // as a backstop — the engine's own boxes lie inside it, and a
            // checkpoint's box is validated on restore (v3 fix-layer
            // review); `readSymbol` has no bounds check of its own.
            let minX = max(bbox.minX, 0), maxX = min(bbox.maxX, grid.width - 1)
            let minY = max(bbox.minY, 0), maxY = min(bbox.maxY, grid.height - 1)
            var y = minY
            while y <= maxY {
                var x = minX
                while x <= maxX {
                    let symbol = grid.readSymbol(x, y)
                    if symbol != 0 {
                        symbolCountsInBox[Int(symbol)] += 1
                        nonBlankInBox += 1
                    }
                    if x == maxX { break }
                    x += 1
                }
                if y == maxY { break }
                y += 1
            }
        }
        let blankCount = area - nonBlankInBox
        var s1 = 0.0
        let total = Double(area)
        if blankCount > 0 {
            let p = Double(blankCount) / total
            s1 -= p * log2(p)
        }
        for count in symbolCountsInBox where count > 0 {
            let p = Double(count) / total
            s1 -= p * log2(p)
        }

        // 2×2 patches: all origins with the patch fully inside the bbox.
        // Non-all-blank patches are enumerated near allocated cells; the
        // (typically astronomical) remainder is the all-blank patch type.
        var s2 = 0.0
        let patchW = bbox.width - 1
        let patchH = bbox.height - 1
        if patchW > 0, patchH > 0 {
            let totalPatches = patchW * patchH
            // Flat K⁴ histogram for K ≤ 16 (≤ 65,536 slots); a dictionary
            // above that. The dictionary increment alone was ~40% of the
            // old per-patch cost (F066).
            let flat = rule.symbolCount <= 16
            var flatCounts = [Int](repeating: 0, count: flat ? 1 << 16 : 0)
            var patchCounts: [UInt32: Int] = [:]
            var nonBlankPatches = 0
            @inline(__always)
            func accumulate(_ s00: UInt8, _ s10: UInt8, _ s01: UInt8, _ s11: UInt8) {
                if flat {
                    let key = Int(s00) | Int(s10) << 4 | Int(s01) << 8 | Int(s11) << 12
                    if key != 0 {
                        flatCounts[key] += 1
                        nonBlankPatches += 1
                    }
                } else {
                    let key = UInt32(s00) | UInt32(s10) << 8 | UInt32(s01) << 16
                        | UInt32(s11) << 24
                    if key != 0 {
                        patchCounts[key, default: 0] += 1
                        nonBlankPatches += 1
                    }
                }
            }
            switch storage {
            case .sparse(let grid):
                // Reads through the four tile pointers an origin can touch
                // (its own, right, up, up-right), refetched only when the
                // origin crosses a tile boundary — never a dictionary
                // lookup per cell (F066).
                let tiles = grid.tiles
                var cachedTX = Int32.max, cachedTY = Int32.max
                var p00: UnsafeMutablePointer<UInt8>?
                var p10: UnsafeMutablePointer<UInt8>?
                var p01: UnsafeMutablePointer<UInt8>?
                var p11: UnsafeMutablePointer<UInt8>?
                enumeratePatchOrigins(bbox: bbox) { x, y in
                    let tx = x >> Tile.shift, ty = y >> Tile.shift
                    if tx != cachedTX || ty != cachedTY {
                        cachedTX = tx
                        cachedTY = ty
                        p00 = tiles[TileCoord(tx: tx, ty: ty)]?.symbols
                        p10 = tiles[TileCoord(tx: tx &+ 1, ty: ty)]?.symbols
                        p01 = tiles[TileCoord(tx: tx, ty: ty &+ 1)]?.symbols
                        p11 = tiles[TileCoord(tx: tx &+ 1, ty: ty &+ 1)]?.symbols
                    }
                    let lx = Int(x & Tile.mask), ly = Int(y & Tile.mask)
                    let i = ly << Tile.shift | lx
                    let s00 = p00?[i] ?? 0
                    let s10 = lx < 63 ? (p00?[i + 1] ?? 0) : (p10?[ly << Tile.shift] ?? 0)
                    let s01 = ly < 63 ? (p00?[i + Tile.size] ?? 0) : (p01?[lx] ?? 0)
                    let s11: UInt8
                    if lx < 63 {
                        s11 = ly < 63 ? (p00?[i + Tile.size + 1] ?? 0) : (p01?[lx + 1] ?? 0)
                    } else {
                        s11 = ly < 63 ? (p10?[(ly + 1) << Tile.shift] ?? 0) : (p11?[0] ?? 0)
                    }
                    accumulate(s00, s10, s01, s11)
                }
            case .torus:
                enumeratePatchOrigins(bbox: bbox) { x, y in
                    accumulate(
                        readSymbolRaw(x, y), readSymbolRaw(x + 1, y),
                        readSymbolRaw(x, y + 1), readSymbolRaw(x + 1, y + 1))
                }
            }
            let blankPatches = totalPatches - nonBlankPatches
            let patchTotal = Double(totalPatches)
            if blankPatches > 0 {
                let p = Double(blankPatches) / patchTotal
                s2 -= p * log2(p)
            }
            if flat {
                for count in flatCounts where count > 0 {
                    let p = Double(count) / patchTotal
                    s2 -= p * log2(p)
                }
            } else {
                for count in patchCounts.values {
                    let p = Double(count) / patchTotal
                    s2 -= p * log2(p)
                }
            }
            s2 /= 4
        }

        return BlockEntropyReadout(cellEntropy: s1, patchEntropy: s2, regionArea: area)
    }

    /// The bounding box of every non-blank cell, or nil on a blank world —
    /// one pass over the allocated regions. The track bounding box is a
    /// visit-only high-water mark (Stats, QUESTIONS Q2/Q15): a pattern
    /// preset's cells, a random region and pencil-drawn cells no head has
    /// reached lie outside it, so the §7 PNG exports union the two (review
    /// F180 — the RL simulator at step 0 exported as a 1×1 PNG).
    public func nonBlankBoundingBox() -> CellRect? {
        var box: (minX: Int, minY: Int, maxX: Int, maxY: Int)?
        forEachNonBlankCellFast { x, y, _ in
            let x = Int(x), y = Int(y)
            if let current = box {
                box = (min(current.minX, x), min(current.minY, y), max(current.maxX, x), max(current.maxY, y))
            } else {
                box = (x, y, x, y)
            }
        }
        guard let box else { return nil }
        return CellRect(
            minX: Int32(box.minX), minY: Int32(box.minY), maxX: Int32(box.maxX), maxY: Int32(box.maxY))
    }

    /// Visits every non-blank cell without materialising an array.
    public func forEachNonBlankCellFast(_ body: (Int32, Int32, UInt8) -> Void) {
        switch storage {
        case .sparse(let grid):
            for (coord, tile) in grid.tiles {
                let baseX = coord.tx << Tile.shift
                let baseY = coord.ty << Tile.shift
                for index in 0..<Tile.cellCount {
                    let symbol = tile.symbols[index]
                    if symbol != 0 {
                        body(baseX + Int32(index & 63), baseY + Int32(index >> Tile.shift), symbol)
                    }
                }
            }
        case .torus(let grid):
            grid.forEachNonBlankCell(body)
        }
    }

    /// Enumerates every 2×2 patch origin inside `bbox` whose patch could
    /// contain a non-blank cell, plus enough all-blank origins to keep the
    /// bookkeeping exact (origins inside allocated tiles). Origins whose
    /// entire patch lies in unallocated space are *not* visited — they are
    /// the all-blank remainder.
    private func enumeratePatchOrigins(bbox: CellRect, _ body: (Int32, Int32) -> Void) {
        // Strip bounds in Int: the tiles holding Int32.min / Int32.max
        // coordinates overflowed the old `y0 - 1` / `x0 + 64` (F055).
        let maxOX = Int(bbox.maxX) - 1
        let maxOY = Int(bbox.maxY) - 1
        guard maxOX >= Int(bbox.minX), maxOY >= Int(bbox.minY) else { return }

        switch storage {
        case .torus:
            // Finite grid: walk the region directly.
            var y = Int(bbox.minY)
            while y <= maxOY {
                var x = Int(bbox.minX)
                while x <= maxOX {
                    body(Int32(x), Int32(y))
                    x += 1
                }
                y += 1
            }
        case .sparse(let grid):
            // Each allocated tile scans its own cells plus the one-cell
            // left/bottom border strips whose owning tile is unallocated
            // (a patch with its origin just outside an allocated tile can
            // still reach into it). Ownership dedupes overlaps.
            let tiles = grid.tiles
            func allocated(_ x: Int32, _ y: Int32) -> Bool {
                tiles[TileCoord(tx: x >> Tile.shift, ty: y >> Tile.shift)] != nil
            }
            for coord in tiles.keys {
                let x0 = coord.tx << Tile.shift
                let y0 = coord.ty << Tile.shift
                let startXWide = max(Int(x0) - 1, Int(bbox.minX))
                let startYWide = max(Int(y0) - 1, Int(bbox.minY))
                let endXWide = min(Int(x0) + Tile.size - 1, maxOX)
                let endYWide = min(Int(y0) + Tile.size - 1, maxOY)
                guard startXWide <= endXWide, startYWide <= endYWide else { continue }
                // Back in Int32: every value now lies inside the bbox, and
                // x + 1 / y + 1 below stay ≤ bbox.max (origins stop one short).
                let startX = Int32(startXWide), endX = Int32(endXWide)
                let startY = Int32(startYWide), endY = Int32(endYWide)
                var y = startY
                while y <= endY {
                    var x = startX
                    while x <= endX {
                        // Claim rule: an origin is visited by the tile that
                        // owns it; border origins in unallocated space fall
                        // to the first allocated tile among (right, up,
                        // up-right). The left strip's origin has this tile
                        // as its right neighbour, so the strip claims it
                        // outright; the bottom strip's origin is claimed by
                        // its RIGHT neighbour first, so this tile (its up
                        // neighbour) takes it only when that tile is
                        // unallocated too — two diagonally adjacent tiles
                        // whose shared neighbour is missing otherwise both
                        // counted the corner origin between them (review
                        // F056). The three predicates are exclusive and
                        // exhaustive, so no origin is lost or doubled.
                        let inTileX = x >= x0
                        let inTileY = y >= y0
                        if inTileX && inTileY {
                            body(x, y)
                        } else if !inTileX && inTileY {
                            if !allocated(x, y) { body(x, y) }
                        } else if inTileX && !inTileY {
                            if !allocated(x, y), !allocated(x + 1, y) { body(x, y) }
                        } else {
                            if !allocated(x, y), !allocated(x + 1, y), !allocated(x, y + 1) {
                                body(x, y)
                            }
                        }
                        x += 1
                    }
                    y += 1
                }
            }
        }
    }

    // MARK: Box-counting dimension

    /// §4.5's box-counting dimension of the track set, or nil when the
    /// track is empty or degenerate (a single box at every size), or when
    /// a torus holds more than `maxCells` cells (its fold is O(grid area);
    /// the Lab's paused refresh passes a valve). Cost is O(allocated
    /// tiles) on the plane; call on demand.
    public func boxCountingDimension(maxCells: Int = .max) -> BoxDimensionReadout? {
        var counts = [Int](repeating: 0, count: 7)  // sides 1, 2, 4, …, 64
        switch storage {
        case .sparse(let grid):
            for tile in grid.tiles.values {
                accumulateTileFold(track: tile.track, into: &counts)
            }
        case .torus(let grid):
            guard Int(grid.width) * Int(grid.height) <= maxCells else { return nil }
            accumulateTorusFold(grid, into: &counts)
        }
        guard counts[0] > 0 else { return nil }
        // Degenerate as documented: one occupied box at every size (a
        // single-cell track at step 0) has no slope to fit — the fit gave
        // −0.0 and the Measure tab printed "−0.000" (review F285).
        guard counts.contains(where: { $0 != counts[0] }) else { return nil }

        // Least squares of ln N against ln a; D = −slope.
        var xs: [Double] = []
        var ys: [Double] = []
        for (level, count) in counts.enumerated() where count > 0 {
            xs.append(log(Double(1 << level)))
            ys.append(log(Double(count)))
        }
        guard xs.count >= 2 else { return nil }
        let mx = xs.reduce(0, +) / Double(xs.count)
        let my = ys.reduce(0, +) / Double(ys.count)
        var num = 0.0
        var den = 0.0
        for i in xs.indices {
            num += (xs[i] - mx) * (ys[i] - my)
            den += (xs[i] - mx) * (xs[i] - mx)
        }
        guard den > 0 else { return nil }
        let d = -num / den
        return BoxDimensionReadout(
            dimension: d,
            counts: counts.enumerated().map { BoxCount(side: 1 << $0.offset, count: $0.element) },
            fitRange: "dyadic boxes 1–64 (7 sizes, grid-aligned)")
    }

    /// OR-folds one 64×64 track plane through levels 1…64, accumulating the
    /// occupied-box count per level. Grid-aligned dyadic boxes of side ≤ 64
    /// never cross 64-aligned tiles, so tiles fold independently.
    private func accumulateTileFold(track: UnsafeMutablePointer<UInt8>, into counts: inout [Int]) {
        // Level 0: 64 rows of 64 bits.
        var rows = [UInt64](repeating: 0, count: 64)
        let raw = UnsafeRawPointer(track)
        var occupied = 0
        for r in 0..<64 {
            let word = raw.loadUnaligned(fromByteOffset: r << 3, as: UInt64.self)
            rows[r] = word
            occupied += word.nonzeroBitCount
        }
        guard occupied > 0 else { return }
        counts[0] += occupied

        var size = 64
        for level in 1...6 {
            let half = size >> 1
            var folded = [UInt64](repeating: 0, count: half)
            var levelCount = 0
            for r in 0..<half {
                let combined = rows[2 * r] | rows[2 * r + 1]
                let compact = Self.compactEvenOrOddBitPairs(combined)
                folded[r] = compact
                levelCount += compact.nonzeroBitCount
            }
            counts[level] += levelCount
            rows = folded
            size = half
        }
    }

    /// ORs each adjacent bit pair of the low `2k` bits into `k` bits:
    /// out bit i = in bit 2i | in bit 2i+1.
    private static func compactEvenOrOddBitPairs(_ v: UInt64) -> UInt64 {
        var x = (v | (v >> 1)) & 0x5555_5555_5555_5555
        x = (x | (x >> 1)) & 0x3333_3333_3333_3333
        x = (x | (x >> 2)) & 0x0F0F_0F0F_0F0F_0F0F
        x = (x | (x >> 4)) & 0x00FF_00FF_00FF_00FF
        x = (x | (x >> 8)) & 0x0000_FFFF_0000_FFFF
        x = (x | (x >> 16)) & 0x0000_0000_FFFF_FFFF
        return x
    }

    /// Generic fold for the torus's flat track plane (rows are not
    /// word-aligned for arbitrary widths, so bits are repacked first).
    private func accumulateTorusFold(_ grid: TorusGrid, into counts: inout [Int]) {
        let w = Int(grid.width)
        let h = Int(grid.height)
        let buffers = grid.copyBuffers()
        let track = buffers.track
        var wordsPerRow = (w + 63) >> 6
        var rows = [[UInt64]](repeating: [UInt64](repeating: 0, count: wordsPerRow), count: h)
        var occupied = 0
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                if track[i >> 3] & (1 << (UInt8(truncatingIfNeeded: i) & 7)) != 0 {
                    rows[y][x >> 6] |= 1 << UInt64(x & 63)
                    occupied += 1
                }
            }
        }
        guard occupied > 0 else { return }
        counts[0] += occupied

        var height = h
        var width = w
        for level in 1...6 {
            let newHeight = (height + 1) >> 1
            let newWidth = (width + 1) >> 1
            let newWordsPerRow = (newWidth + 63) >> 6
            var folded = [[UInt64]](
                repeating: [UInt64](repeating: 0, count: newWordsPerRow), count: newHeight)
            var levelCount = 0
            for r in 0..<newHeight {
                let a = rows[2 * r]
                let b = 2 * r + 1 < height ? rows[2 * r + 1] : nil
                for wordIndex in 0..<wordsPerRow {
                    let combined = a[wordIndex] | (b?[wordIndex] ?? 0)
                    let compact = Self.compactEvenOrOddBitPairs(combined)
                    // Compacted 32 bits land at bit offset (wordIndex*64)/2.
                    let bitOffset = wordIndex << 5
                    folded[r][bitOffset >> 6] |= compact << UInt64(bitOffset & 63)
                }
                for word in folded[r] {
                    levelCount += word.nonzeroBitCount
                }
            }
            counts[level] += levelCount
            rows = folded
            height = newHeight
            width = newWidth
            wordsPerRow = newWordsPerRow
        }
    }

    /// Test hook (§11.12): marks track cells directly so synthetic sets
    /// (a segment, a filled square) can be measured without running a
    /// machine. SPI so it never surfaces in the app.
    @_spi(Testing) public func _markTrackForTesting(_ cells: [CellCoord]) {
        generation &+= 1
        let grid = anyGrid
        for cell in cells {
            let p = topology.wrap(cell)
            if grid.markTrack(p.x, p.y, generation: generation) {
                distinctCellsVisited += 1
                if trackBoundingBox == nil {
                    trackBoundingBox = CellRect(cell: p)
                } else {
                    trackBoundingBox!.formUnion(p)
                }
                detectors?.noteVisit(p.x, p.y)
            }
        }
    }
}
