// Grid storage — SPEC.md §4.2. Infinite topology: sparse 64×64 tiles,
// UInt8 symbols, allocation only on first non-blank write or first visit,
// generation stamps for dirty tracking. Torus topology: one flat buffer with
// the same bookkeeping. Both carry the always-on track bit-plane (1 bit per
// cell: every cell a head has ever occupied).

/// Coordinate of a 64×64 tile: (x >> 6, y >> 6).
struct TileCoord: Hashable, Comparable, Sendable {
    var tx: Int32
    var ty: Int32

    static func < (a: TileCoord, b: TileCoord) -> Bool {
        (a.ty, a.tx) < (b.ty, b.tx)
    }
}

/// One 64×64 tile: 4,096 symbol bytes + 512 track-plane bytes + a generation
/// stamp. Class-based so pointers stay stable while the simulator lives.
final class Tile {
    static let shift = 6
    static let size = 64
    static let mask: Int32 = 63
    static let cellCount = 4096
    static let trackByteCount = 512

    let symbols: UnsafeMutablePointer<UInt8>
    let track: UnsafeMutablePointer<UInt8>
    /// Trail-age plane (§5.2): per cell, the low 32 bits of the step of the
    /// most recent head visit, plus one (0 = not visited since the overlay
    /// was enabled). Allocated only while trail ages are on.
    private(set) var ages: UnsafeMutablePointer<UInt32>?
    /// The simulator's trail epoch this plane was last written under. A
    /// rewind bumps the epoch instead of zeroing every plane (review F016:
    /// that memset and re-stamp made each step-back O(aged tiles) and
    /// re-snapshotted the whole world); a plane behind the epoch reads as
    /// cleared and is zeroed lazily on its next write.
    var agesEpoch: UInt64 = 0
    /// Simulator generation of the last mutation (dirty tracking for §4.3
    /// snapshots).
    var generation: UInt64 = 0

    init() {
        symbols = .allocate(capacity: Self.cellCount)
        symbols.initialize(repeating: 0, count: Self.cellCount)
        track = .allocate(capacity: Self.trackByteCount)
        track.initialize(repeating: 0, count: Self.trackByteCount)
    }

    @inline(__always)
    func ensureAges() -> UnsafeMutablePointer<UInt32> {
        if let ages { return ages }
        let fresh = UnsafeMutablePointer<UInt32>.allocate(capacity: Self.cellCount)
        fresh.initialize(repeating: 0, count: Self.cellCount)
        ages = fresh
        return fresh
    }

    func dropAges() {
        ages?.deallocate()
        ages = nil
    }

    deinit {
        symbols.deallocate()
        track.deallocate()
        ages?.deallocate()
    }
}

/// Internal storage interface. Positions passed in are already wrapped
/// (torus) or unbounded (infinite). Class-constrained so the simulator's
/// generic step code devirtualises and the storage is never copied.
protocol SimGrid: AnyObject {
    func readSymbol(_ x: Int32, _ y: Int32) -> UInt8
    /// Writes and returns the old symbol. `generation` stamps dirty state.
    func writeSymbol(_ s: UInt8, _ x: Int32, _ y: Int32, generation: UInt64) -> UInt8
    /// Marks the track bit; returns true if it was newly set.
    func markTrack(_ x: Int32, _ y: Int32, generation: UInt64) -> Bool
    /// Clears a track bit (undo-ring step-back only).
    func unmarkTrack(_ x: Int32, _ y: Int32, generation: UInt64)
    /// Reads the track bit.
    func isTracked(_ x: Int32, _ y: Int32) -> Bool
    /// All non-blank cells, unordered.
    func nonBlankCells() -> [(CellCoord, UInt8)]
    /// Visits every tracked cell until `body` returns false; returns false
    /// on early exit. Iteration order is unspecified.
    func forEachTrackedCell(_ body: (Int32, Int32) -> Bool) -> Bool
    /// Trail-age plane (§5.2): allocated only while enabled; disabling
    /// frees every plane.
    func setTrail(enabled: Bool)
    /// Records a visit time (pass the low-32 step plus one; call only while
    /// trail is enabled). `epoch` is the simulator's trail epoch: a plane
    /// behind it is zeroed before the write (a rewind cleared it).
    func recordAge(_ x: Int32, _ y: Int32, stored: UInt32, generation: UInt64, epoch: UInt64)
    /// Age-plane bytes currently allocated (§7.8 accounting). O(1).
    var ageBytes: Int { get }
    /// Planes the trail-age sweep has to visit (review F003).
    var agePlaneCount: Int { get }
    /// Restarts the sweep's cursor (a new 2²⁹-step window).
    func resetAgeSweep()
    /// Visits up to `budget` planes from the cursor, clamping entries older
    /// than 2³¹ steps to the stale sentinel and stamping clamped planes
    /// dirty. Returns true while planes remain in this pass.
    func sweepAges(currentAge: UInt32, budget: Int, epoch: UInt64, generation: UInt64) -> Bool
}

extension Tile {
    /// Clamps every entry of an age plane older than 2³¹ steps to the
    /// sentinel exactly 2³¹ behind `currentAge` (review F003); true when
    /// any entry changed. The sentinel is never the plane's "never
    /// visited" 0: at `currentAge == 2³¹` it lands one step nearer
    /// (post-batch review — writing 0 would have dropped the cells from
    /// the overlay for good, the next sweep skipping them).
    @inline(__always)
    static func clampStaleAges(
        _ ages: UnsafeMutablePointer<UInt32>, count: Int, currentAge: UInt32
    ) -> Bool {
        let threshold: UInt32 = 1 << 31
        var sentinel = currentAge &- threshold
        if sentinel == 0 { sentinel = 1 }
        var changed = false
        var i = 0
        while i < count {
            let stored = ages[i]
            if stored != 0, currentAge &- stored > threshold {
                ages[i] = sentinel
                changed = true
            }
            i += 1
        }
        return changed
    }
}

/// Sparse tile grid for the infinite topology.
final class SparseGrid: SimGrid {
    private(set) var tiles: [TileCoord: Tile] = [:]

    /// Checkpoint restore: adopt a fully-built tile set wholesale,
    /// dropping whatever the fresh init wrote (the origin visit mark) and
    /// invalidating the one-entry lookup cache and the dirty list.
    func replaceTiles(_ newTiles: [TileCoord: Tile]) {
        tiles = newTiles
        cachedCoord = TileCoord(tx: .max, ty: .max)
        cachedTile = nil
        agePlaneCount = 0
        agedTiles.removeAll(keepingCapacity: false)
        ageSweepCursor = 0
        dirtyOverflow = true
        dirtyList.removeAll(keepingCapacity: false)
    }

    // Dirty list (review F077): every tile stamped with a generation above
    // `dirtyFloor` is listed — once per generation it was touched in — so a
    // snapshot for a consumer whose watermark is at or past the floor costs
    // O(dirty tiles) instead of a walk over every allocated tile (0.2–2 ms
    // per pull at 100k–400k tiles, paid once per run-loop batch). Bounded:
    // past the cap (a headless user that never pulls) the list is dropped
    // and the next snapshot falls back to the full scan, which resets it.
    private(set) var dirtyList: [(coord: TileCoord, tile: Tile)] = []
    private(set) var dirtyFloor: UInt64 = 0
    private(set) var dirtyOverflow = false
    static let dirtyListCap = 1 << 18

    /// True when a snapshot since `generation` can be served from the list.
    func dirtyListServes(since generation: UInt64) -> Bool {
        !dirtyOverflow && generation >= dirtyFloor
    }

    /// A pull is current through `generation`. A complete pull (the
    /// watermark is the grid's own generation) leaves nothing dirty, so the
    /// list resets — overflow included; a partial one drops the entries at
    /// or below the watermark and advances the floor. The floor never
    /// moves down: a consumer behind it is served by the full scan, and
    /// lowering the floor for it would promise tiles the list never held.
    func consumeDirtyList(through generation: UInt64, complete: Bool) {
        if complete {
            dirtyOverflow = false
            dirtyList.removeAll(keepingCapacity: true)
            dirtyFloor = max(dirtyFloor, generation)
        } else if !dirtyOverflow, generation >= dirtyFloor {
            dirtyList.removeAll { $0.tile.generation <= generation }
            dirtyFloor = generation
        }
    }

    @inline(__always)
    private func stamp(_ tile: Tile, _ x: Int32, _ y: Int32, _ generation: UInt64) {
        if tile.generation != generation {
            tile.generation = generation
            if !dirtyOverflow {
                if dirtyList.count < Self.dirtyListCap {
                    dirtyList.append((TileCoord(tx: x >> Tile.shift, ty: y >> Tile.shift), tile))
                } else {
                    dirtyOverflow = true
                    dirtyList.removeAll(keepingCapacity: false)
                }
            }
        }
    }

    // One-entry cache: the inner loop crosses tile boundaries rarely.
    private var cachedCoord = TileCoord(tx: .max, ty: .max)
    private var cachedTile: Tile?

    @inline(__always)
    private func tile(_ x: Int32, _ y: Int32, createIfMissing: Bool) -> Tile? {
        let coord = TileCoord(tx: x >> Tile.shift, ty: y >> Tile.shift)
        if coord == cachedCoord { return cachedTile }
        if let existing = tiles[coord] {
            cachedCoord = coord
            cachedTile = existing
            return existing
        }
        guard createIfMissing else { return nil }
        let fresh = Tile()
        tiles[coord] = fresh
        cachedCoord = coord
        cachedTile = fresh
        return fresh
    }

    @inline(__always)
    static func localIndex(_ x: Int32, _ y: Int32) -> Int {
        Int((y & Tile.mask) << Tile.shift | (x & Tile.mask))
    }

    @inline(__always)
    func readSymbol(_ x: Int32, _ y: Int32) -> UInt8 {
        guard let tile = tile(x, y, createIfMissing: false) else { return 0 }
        return tile.symbols[Self.localIndex(x, y)]
    }

    @inline(__always)
    func writeSymbol(_ s: UInt8, _ x: Int32, _ y: Int32, generation: UInt64) -> UInt8 {
        guard let tile = tile(x, y, createIfMissing: s != 0) else { return 0 }
        let index = Self.localIndex(x, y)
        let old = tile.symbols[index]
        tile.symbols[index] = s
        stamp(tile, x, y, generation)
        return old
    }

    @inline(__always)
    func markTrack(_ x: Int32, _ y: Int32, generation: UInt64) -> Bool {
        let tile = tile(x, y, createIfMissing: true)!
        let index = Self.localIndex(x, y)
        let bit = UInt8(1 << (index & 7))
        let byte = index >> 3
        if tile.track[byte] & bit != 0 { return false }
        tile.track[byte] |= bit
        stamp(tile, x, y, generation)
        return true
    }

    @inline(__always)
    func unmarkTrack(_ x: Int32, _ y: Int32, generation: UInt64) {
        guard let tile = tile(x, y, createIfMissing: false) else { return }
        let index = Self.localIndex(x, y)
        tile.track[index >> 3] &= ~UInt8(1 << (index & 7))
        stamp(tile, x, y, generation)
    }

    @inline(__always)
    func isTracked(_ x: Int32, _ y: Int32) -> Bool {
        guard let tile = tile(x, y, createIfMissing: false) else { return false }
        let index = Self.localIndex(x, y)
        return tile.track[index >> 3] & (1 << (UInt8(truncatingIfNeeded: index) & 7)) != 0
    }

    func forEachTrackedCell(_ body: (Int32, Int32) -> Bool) -> Bool {
        for (coord, tile) in tiles {
            let baseX = coord.tx << Tile.shift
            let baseY = coord.ty << Tile.shift
            for byteIndex in 0..<Tile.trackByteCount {
                var bits = tile.track[byteIndex]
                if bits == 0 { continue }
                let indexBase = byteIndex << 3
                while bits != 0 {
                    let bit = bits.trailingZeroBitCount
                    bits &= bits - 1
                    let index = indexBase | bit
                    let x = baseX + Int32(index & 63)
                    let y = baseY + Int32(index >> Tile.shift)
                    if !body(x, y) { return false }
                }
            }
        }
        return true
    }

    func nonBlankCells() -> [(CellCoord, UInt8)] {
        var cells: [(CellCoord, UInt8)] = []
        for (coord, tile) in tiles {
            let baseX = coord.tx << Tile.shift
            let baseY = coord.ty << Tile.shift
            for index in 0..<Tile.cellCount {
                let symbol = tile.symbols[index]
                if symbol != 0 {
                    cells.append(
                        (
                            CellCoord(
                                x: baseX + Int32(index) % 64,
                                y: baseY + Int32(index) >> Tile.shift),
                            symbol
                        ))
                }
            }
        }
        return cells
    }

    var tileCount: Int { tiles.count }

    private(set) var trailEnabled = false
    /// Tiles holding an age plane — kept exactly so `ageBytes` is O(1)
    /// (review F037: the per-batch footprint walked every tile).
    private(set) var agePlaneCount = 0
    /// The same tiles in allocation order: the sweep's stable iteration
    /// order (a Dictionary index is invalidated by every tile allocation).
    private var agedTiles: [(coord: TileCoord, tile: Tile)] = []
    private var ageSweepCursor = 0

    func setTrail(enabled: Bool) {
        trailEnabled = enabled
        if !enabled {
            for (_, tile) in tiles { tile.dropAges() }
            agePlaneCount = 0
            agedTiles.removeAll(keepingCapacity: false)
            ageSweepCursor = 0
        }
    }

    func resetAgeSweep() { ageSweepCursor = 0 }

    func sweepAges(currentAge: UInt32, budget: Int, epoch: UInt64, generation: UInt64) -> Bool {
        var visited = 0
        while visited < budget, ageSweepCursor < agedTiles.count {
            let (coord, tile) = agedTiles[ageSweepCursor]
            ageSweepCursor += 1
            visited += 1
            // A plane behind the epoch reads as cleared already.
            guard let ages = tile.ages, tile.agesEpoch == epoch else { continue }
            if Tile.clampStaleAges(ages, count: Tile.cellCount, currentAge: currentAge) {
                stamp(tile, coord.tx << Tile.shift, coord.ty << Tile.shift, generation)
            }
        }
        return ageSweepCursor < agedTiles.count
    }

    @inline(__always)
    func recordAge(_ x: Int32, _ y: Int32, stored: UInt32, generation: UInt64, epoch: UInt64) {
        let tile = tile(x, y, createIfMissing: true)!
        let ages: UnsafeMutablePointer<UInt32>
        if let existing = tile.ages {
            ages = existing
            if tile.agesEpoch != epoch {
                // First write since a rewind cleared the plane: zero it now.
                ages.update(repeating: 0, count: Tile.cellCount)
                tile.agesEpoch = epoch
            }
        } else {
            ages = tile.ensureAges()
            tile.agesEpoch = epoch
            agePlaneCount += 1
            agedTiles.append((TileCoord(tx: x >> Tile.shift, ty: y >> Tile.shift), tile))
        }
        ages[Self.localIndex(x, y)] = stored
        stamp(tile, x, y, generation)
    }

    var ageBytes: Int { trailEnabled ? agePlaneCount * Tile.cellCount * 4 : 0 }
}

/// Flat-buffer grid for the torus topology (§4.2), same bookkeeping: the
/// grid is dirty-tracked per 64×64 block (edge blocks clipped), so a pull
/// copies only the blocks a batch touched instead of the whole buffer
/// (review F008: an 8192² torus copied 72 MB per pull and paid a full CoW
/// copy on the next write), and consumers see the same 64-aligned regions
/// the infinite topology publishes.
final class TorusGrid: SimGrid {
    let width: Int32
    let height: Int32
    private var symbols: [UInt8]
    private var track: [UInt8]
    /// Whole-buffer generation stamp — the cheap early-out for a pull.
    private(set) var generation: UInt64 = 0
    /// Per-block generation stamps, row-major over `blocksWide × blocksHigh`.
    private var blockGenerations: [UInt64]
    let blocksWide: Int
    let blocksHigh: Int

    init(width: Int, height: Int) {
        self.width = Int32(width)
        self.height = Int32(height)
        symbols = [UInt8](repeating: 0, count: width * height)
        track = [UInt8](repeating: 0, count: (width * height + 7) / 8)
        blocksWide = (width + Tile.size - 1) / Tile.size
        blocksHigh = (height + Tile.size - 1) / Tile.size
        blockGenerations = [UInt64](repeating: 0, count: blocksWide * blocksHigh)
    }

    @inline(__always)
    private func index(_ x: Int32, _ y: Int32) -> Int {
        Int(y) * Int(width) + Int(x)
    }

    @inline(__always)
    private func stamp(_ x: Int32, _ y: Int32, _ generation: UInt64) {
        self.generation = generation
        let b = Int(y >> Tile.shift) * blocksWide + Int(x >> Tile.shift)
        if blockGenerations[b] != generation { blockGenerations[b] = generation }
    }

    @inline(__always)
    func readSymbol(_ x: Int32, _ y: Int32) -> UInt8 {
        symbols[index(x, y)]
    }

    @inline(__always)
    func writeSymbol(_ s: UInt8, _ x: Int32, _ y: Int32, generation: UInt64) -> UInt8 {
        let i = index(x, y)
        let old = symbols[i]
        symbols[i] = s
        stamp(x, y, generation)
        return old
    }

    @inline(__always)
    func markTrack(_ x: Int32, _ y: Int32, generation: UInt64) -> Bool {
        let i = index(x, y)
        let bit: UInt8 = 1 << (UInt8(truncatingIfNeeded: i) & 7)
        if track[i >> 3] & bit != 0 { return false }
        track[i >> 3] |= bit
        stamp(x, y, generation)
        return true
    }

    @inline(__always)
    func unmarkTrack(_ x: Int32, _ y: Int32, generation: UInt64) {
        let i = index(x, y)
        track[i >> 3] &= ~(1 << (UInt8(truncatingIfNeeded: i) & 7))
        stamp(x, y, generation)
    }

    // MARK: Blocks

    /// Generation of block (bx, by).
    func blockGeneration(_ bx: Int, _ by: Int) -> UInt64 {
        blockGenerations[by * blocksWide + bx]
    }

    /// The clipped extent of block (bx, by): origin and size in cells.
    func blockRect(_ bx: Int, _ by: Int) -> (x: Int32, y: Int32, width: Int, height: Int) {
        let x = Int32(bx * Tile.size), y = Int32(by * Tile.size)
        return (x, y, min(Tile.size, Int(width) - bx * Tile.size), min(Tile.size, Int(height) - by * Tile.size))
    }

    /// Row-major copies of one block's symbols, track bits (repacked to
    /// the block's own local index order) and ages.
    func copyBlock(_ bx: Int, _ by: Int) -> (symbols: [UInt8], track: [UInt8], ages: [UInt32]?) {
        let r = blockRect(bx, by)
        var blockSymbols = [UInt8](repeating: 0, count: r.width * r.height)
        var blockTrack = [UInt8](repeating: 0, count: (r.width * r.height + 7) / 8)
        var blockAges: [UInt32]? = ages == nil ? nil : [UInt32](repeating: 0, count: r.width * r.height)
        let w = Int(width)
        for row in 0..<r.height {
            let source = (Int(r.y) + row) * w + Int(r.x)
            let target = row * r.width
            blockSymbols.withUnsafeMutableBufferPointer { out in
                symbols.withUnsafeBufferPointer { all in
                    UnsafeMutableRawPointer(out.baseAddress! + target).copyMemory(
                        from: all.baseAddress! + source, byteCount: r.width)
                }
            }
            if let plane = ages {
                blockAges!.withUnsafeMutableBufferPointer { out in
                    plane.withUnsafeBufferPointer { all in
                        UnsafeMutableRawPointer(out.baseAddress! + target).copyMemory(
                            from: all.baseAddress! + source, byteCount: r.width * 4)
                    }
                }
            }
            for column in 0..<r.width {
                let i = source + column
                if track[i >> 3] & (1 << (UInt8(truncatingIfNeeded: i) & 7)) != 0 {
                    let local = target + column
                    blockTrack[local >> 3] |= 1 << (UInt8(truncatingIfNeeded: local) & 7)
                }
            }
        }
        return (blockSymbols, blockTrack, blockAges)
    }

    @inline(__always)
    func isTracked(_ x: Int32, _ y: Int32) -> Bool {
        guard x >= 0, x < width, y >= 0, y < height else { return false }
        let i = index(x, y)
        return track[i >> 3] & (1 << (UInt8(truncatingIfNeeded: i) & 7)) != 0
    }

    func forEachTrackedCell(_ body: (Int32, Int32) -> Bool) -> Bool {
        for byteIndex in 0..<track.count {
            var bits = track[byteIndex]
            if bits == 0 { continue }
            let indexBase = byteIndex << 3
            while bits != 0 {
                let bit = bits.trailingZeroBitCount
                bits &= bits - 1
                let index = indexBase | bit
                if index >= Int(width) * Int(height) { break }
                let x = Int32(index % Int(width))
                let y = Int32(index / Int(width))
                if !body(x, y) { return false }
            }
        }
        return true
    }

    func nonBlankCells() -> [(CellCoord, UInt8)] {
        var cells: [(CellCoord, UInt8)] = []
        for i in 0..<symbols.count where symbols[i] != 0 {
            cells.append(
                (CellCoord(x: Int32(i % Int(width)), y: Int32(i / Int(width))), symbols[i]))
        }
        return cells
    }

    /// Visits every non-blank cell in `nonBlankCells()`'s order (row-major,
    /// index ascending) without materialising the list — a 2²⁸-cell torus
    /// used to allocate gigabytes of tuples for a bounding box (post-batch
    /// review of Batch 4).
    func forEachNonBlankCell(_ body: (Int32, Int32, UInt8) -> Void) {
        let w = Int(width)
        symbols.withUnsafeBufferPointer { buffer in
            let p = buffer.baseAddress!
            var i = 0
            let total = buffer.count
            while i < total {
                let symbol = p[i]
                if symbol != 0 {
                    body(Int32(i % w), Int32(i / w), symbol)
                }
                i += 1
            }
        }
    }

    /// Snapshot copies for the renderer.
    func copyBuffers() -> (symbols: [UInt8], track: [UInt8]) {
        (symbols, track)
    }

    /// Checkpoint restore (format v2): adopt whole buffers, every block
    /// stamped so the first pull copies all of them. False when a buffer
    /// has the wrong length (the caller refuses the stream).
    func replace(symbols newSymbols: [UInt8], track newTrack: [UInt8]) -> Bool {
        guard newSymbols.count == symbols.count, newTrack.count == track.count else {
            return false
        }
        symbols = newSymbols
        track = newTrack
        generation = 1
        for i in blockGenerations.indices { blockGenerations[i] = 1 }
        ages = nil
        ageSweepCursor = 0
        return true
    }

    private var ages: [UInt32]?

    func setTrail(enabled: Bool) {
        if enabled {
            if ages == nil {
                ages = [UInt32](repeating: 0, count: Int(width) * Int(height))
            }
        } else {
            ages = nil
        }
    }

    @inline(__always)
    func recordAge(_ x: Int32, _ y: Int32, stored: UInt32, generation: UInt64, epoch: UInt64) {
        guard ages != nil else { return }
        ages![index(x, y)] = stored
        stamp(x, y, generation)
    }

    /// Zeroes the whole plane (a single buffer: the torus clears eagerly)
    /// and stamps every block. One memset: the per-element loop re-checked
    /// the optional and uniqueness 16.7M times at 4096² — 34 ms per
    /// step-back call (review F018).
    func clearAges(generation: UInt64) {
        guard ages != nil else { return }
        ages!.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        self.generation = generation
        for i in blockGenerations.indices { blockGenerations[i] = generation }
    }

    var ageBytes: Int { (ages?.count ?? 0) * 4 }

    /// The flat plane in 4,096-entry slices (one per "plane" of budget).
    var agePlaneCount: Int {
        guard let ages else { return 0 }
        return (ages.count + Tile.cellCount - 1) / Tile.cellCount
    }
    private var ageSweepCursor = 0
    func resetAgeSweep() { ageSweepCursor = 0 }

    func sweepAges(currentAge: UInt32, budget: Int, epoch: UInt64, generation: UInt64) -> Bool {
        guard ages != nil else { return false }
        let total = ages!.count
        let start = ageSweepCursor * Tile.cellCount
        guard start < total else { return false }
        let end = min(total, start + budget * Tile.cellCount)
        ageSweepCursor += budget
        let changed = ages!.withUnsafeMutableBufferPointer { buffer in
            Tile.clampStaleAges(buffer.baseAddress! + start, count: end - start, currentAge: currentAge)
        }
        if changed {
            // Every block the slice touches is stamped: a cleared block is
            // re-pulled by the mirror.
            self.generation = generation
            let w = Int(width)
            var i = start
            while i < end {
                let x = Int32(i % w), y = Int32(i / w)
                let b = Int(y >> Tile.shift) * blocksWide + Int(x >> Tile.shift)
                blockGenerations[b] = generation
                // Jump to the next block boundary on this row.
                let nextBlockX = (Int(x) | 63) + 1
                i += min(nextBlockX, w) - Int(x)
            }
        }
        return end < total
    }

    func copyAges() -> [UInt32]? { ages }
}
