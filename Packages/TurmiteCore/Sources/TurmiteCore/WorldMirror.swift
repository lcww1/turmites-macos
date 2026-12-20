/// A consumer-side accumulation of `SimSnapshot` deltas: the renderer's (and
/// software fallback's, and future exporters') CPU copy of the world.
///
/// Pull loop contract (§4.3): call `SimulationController.pullSnapshot(since:
/// mirror.generation)` and `apply` the result — the watermark round trip
/// guarantees no dirty tile or event is ever lost, no matter how slowly the
/// consumer pulls.
public struct WorldMirror: Sendable {
    /// Regions keyed by origin cell: 64×64 tiles for the infinite
    /// topology, 64-aligned edge-clipped blocks for a torus.
    public private(set) var tiles: [CellCoord: TileSnapshot] = [:]
    /// Payload bytes currently held (symbols, track bits, ages) — the §7.8
    /// mirror budget is a byte budget, since a region with an age plane
    /// weighs ~21 KB against ~4.7 KB without one (review F134).
    public private(set) var payloadBytes = 0
    /// The engine's trail epoch at the last apply: a region whose
    /// `agesEpoch` is older carries a cleared plane (review F016).
    public private(set) var trailEpoch: UInt64 = 0
    public private(set) var heads: [Head] = []
    public private(set) var stepCount: UInt64 = 0
    public private(set) var stats = SimulationStats()
    /// Watermark to pass back to `pullSnapshot(since:)`.
    public private(set) var generation: UInt64 = 0
    /// Origins updated by the most recent `apply`/`reinsert` (the renderer's
    /// upload set).
    public private(set) var lastDirtyOrigins: [CellCoord] = []
    /// Regions whose payload was dropped by `evictPayloads` and not yet
    /// re-materialised — the world still holds them (§7.8 memory budgets);
    /// re-fetch via `Simulator.snapshotRegion` + `reinsert` before viewing.
    public private(set) var evictedOrigins: Set<CellCoord> = []

    public init() {}

    public mutating func apply(_ snapshot: SimSnapshot) {
        lastDirtyOrigins.removeAll(keepingCapacity: true)
        for tile in snapshot.dirtyTiles {
            store(tile)
            lastDirtyOrigins.append(tile.origin)
        }
        heads = snapshot.heads
        stepCount = snapshot.stepCount
        stats = snapshot.stats
        generation = snapshot.generation
        if snapshot.trailEpoch != trailEpoch {
            trailEpoch = snapshot.trailEpoch
            dropStaleAges()
        }
    }

    /// Frees every age plane the current epoch has cleared — a rewind, or
    /// the overlay switched off and on — instead of holding ~16 KB per
    /// region until each happens to be re-pulled (review F002: §7.8's
    /// "disable trail-age" remedy freed the engine's planes while the
    /// mirror kept up to 1 GB of dead ones). The renderers already read a
    /// stale plane as cleared, so nothing is re-dirtied.
    private mutating func dropStaleAges() {
        for (origin, tile) in tiles where tile.ages != nil && tile.agesEpoch != trailEpoch {
            payloadBytes -= tile.payloadBytes
            let stripped = TileSnapshot(
                origin: tile.origin, width: tile.width, height: tile.height,
                symbols: tile.symbols, track: tile.track, ages: nil, agesEpoch: trailEpoch)
            payloadBytes += stripped.payloadBytes
            tiles[origin] = stripped
        }
    }

    private mutating func store(_ tile: TileSnapshot) {
        if let old = tiles.updateValue(tile, forKey: tile.origin) {
            payloadBytes -= old.payloadBytes
        }
        payloadBytes += tile.payloadBytes
        evictedOrigins.remove(tile.origin)
    }

    /// The region's age plane if it is current (nil for a plane a rewind
    /// cleared, or none).
    public func currentAges(of tile: TileSnapshot) -> [UInt32]? {
        tile.agesEpoch == trailEpoch ? tile.ages : nil
    }

    /// Bounds this mirror's memory: keeps the `maximumTiles` payloads nearest
    /// `center` (Chebyshev on origins) and drops the rest, remembering their
    /// origins for later re-materialisation.
    public mutating func evictPayloads(keepingNearest center: CellCoord, maximumTiles: Int) {
        guard tiles.count > maximumTiles else { return }
        evictFarthest(from: center, maximumTiles: maximumTiles, maximumBytes: .max)
    }

    /// Bounds this mirror's memory by bytes: drops the farthest payloads
    /// until `payloadBytes ≤ maximumBytes` (review F134).
    public mutating func evictPayloads(keepingNearest center: CellCoord, maximumBytes: Int) {
        guard payloadBytes > maximumBytes else { return }
        evictFarthest(from: center, maximumTiles: .max, maximumBytes: maximumBytes)
    }

    private mutating func evictFarthest(
        from center: CellCoord, maximumTiles: Int, maximumBytes: Int
    ) {
        // In Int: an Int32 difference (and `abs(Int32.min)`) trapped for a
        // tile at the grid's corner (post-batch review of Q25).
        func distance(_ origin: CellCoord) -> Int {
            max(abs(Int(origin.x) - Int(center.x)), abs(Int(origin.y) - Int(center.y)))
        }
        let byDistance = tiles.keys.sorted { distance($0) > distance($1) }
        for origin in byDistance {
            guard tiles.count > maximumTiles || payloadBytes > maximumBytes else { break }
            if let removed = tiles.removeValue(forKey: origin) {
                payloadBytes -= removed.payloadBytes
                evictedOrigins.insert(origin)
            }
        }
    }

    /// Restores payloads fetched with `Simulator.snapshotRegion`. Sets
    /// `lastDirtyOrigins` so a renderer ingest re-uploads exactly these.
    public mutating func reinsert(_ region: [TileSnapshot]) {
        lastDirtyOrigins.removeAll(keepingCapacity: true)
        for tile in region {
            store(tile)
            lastDirtyOrigins.append(tile.origin)
        }
    }

    /// True when any known-but-evicted region intersects `rect`.
    public func hasEvictedTiles(in rect: CellRect) -> Bool {
        evictedOrigins.contains { origin in
            Int(origin.x) <= Int(rect.maxX) && Int(origin.x) + 64 > Int(rect.minX)
                && Int(origin.y) <= Int(rect.maxY) && Int(origin.y) + 64 > Int(rect.minY)
        }
    }

    /// The extent of the regions that actually hold ink, at region
    /// granularity — what the Lab fits after a backward jump (the track
    /// bounding box is a high-water mark over the whole run, QUESTIONS Q2).
    /// Regions whose payload §7.8 eviction dropped count as inked at their
    /// 64×64 granularity: an evicted region existed in the engine only
    /// because a head wrote or visited it, and a fit must not depend on
    /// which payloads happen to be resident (review F115 — after a long
    /// run the fit framed the 65,536 regions nearest the camera and left
    /// the origin end off screen). A rewound region comes back resident
    /// with blank symbols and is filtered like any other.
    /// Nil when every region is blank. Computed in Int: the last 64-aligned
    /// column's `origin.x + 64` overflowed Int32 (post-batch review of Q25).
    public var inkedBounds: CellRect? {
        var box: (minX: Int, minY: Int, maxX: Int, maxY: Int)?
        for origin in evictedOrigins {
            let minX = Int(origin.x), minY = Int(origin.y)
            let maxX = minX + 63, maxY = minY + 63
            if let current = box {
                box = (
                    min(current.minX, minX), min(current.minY, minY),
                    max(current.maxX, maxX), max(current.maxY, maxY)
                )
            } else {
                box = (minX, minY, maxX, maxY)
            }
        }
        for (origin, tile) in tiles {
            let hasInk = tile.symbols.withUnsafeBytes { raw -> Bool in
                var i = 0
                let words = raw.count >> 3
                while i < words {
                    if raw.loadUnaligned(fromByteOffset: i << 3, as: UInt64.self) != 0 {
                        return true
                    }
                    i += 1
                }
                var j = words << 3
                while j < raw.count {
                    if raw[j] != 0 { return true }
                    j += 1
                }
                return false
            }
            guard hasInk else { continue }
            let minX = Int(origin.x), minY = Int(origin.y)
            let maxX = minX + tile.width - 1, maxY = minY + tile.height - 1
            if let current = box {
                box = (
                    min(current.minX, minX), min(current.minY, minY),
                    max(current.maxX, maxX), max(current.maxY, maxY)
                )
            } else {
                box = (minX, minY, maxX, maxY)
            }
        }
        guard let box else { return nil }
        return CellRect(
            minX: Int32(clamping: box.minX), minY: Int32(clamping: box.minY),
            maxX: Int32(clamping: box.maxX), maxY: Int32(clamping: box.maxY))
    }

    public func symbol(at cell: CellCoord) -> UInt8 {
        guard let (tile, index) = locate(cell) else { return 0 }
        return tile.symbols[index]
    }

    public func isTracked(at cell: CellCoord) -> Bool {
        guard let (tile, index) = locate(cell) else { return false }
        return tile.track[index >> 3] & (1 << (UInt8(truncatingIfNeeded: index) & 7)) != 0
    }

    private func locate(_ cell: CellCoord) -> (TileSnapshot, Int)? {
        // Fast path: the 64-aligned region grid — full tiles on the plane,
        // edge-clipped blocks on a torus (F008).
        let origin = CellCoord(x: cell.x & ~63, y: cell.y & ~63)
        if let tile = tiles[origin] {
            let dx = Int(cell.x - origin.x), dy = Int(cell.y - origin.y)
            if dx < tile.width, dy < tile.height {
                return (tile, dy * tile.width + dx)
            }
        }
        // General path: any region containing the cell.
        for (tileOrigin, tile) in tiles {
            let dx = Int(cell.x) - Int(tileOrigin.x)
            let dy = Int(cell.y) - Int(tileOrigin.y)
            if dx >= 0, dx < tile.width, dy >= 0, dy < tile.height {
                return (tile, dy * tile.width + dx)
            }
        }
        return nil
    }
}
