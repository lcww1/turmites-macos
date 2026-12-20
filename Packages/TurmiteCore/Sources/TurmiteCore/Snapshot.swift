/// A copy of one dirty grid region for the renderer (SPEC.md §4.3: snapshots
/// carry dirty tiles + heads + stats + events; the renderer takes the newest
/// and the simulation never blocks on rendering).
public struct TileSnapshot: Hashable, Sendable {
    /// World coordinate of the region's local (0, 0) cell.
    public let origin: CellCoord
    public let width: Int
    public let height: Int
    /// Row-major symbols, `width × height`.
    public let symbols: [UInt8]
    /// Track bit-plane, 1 bit per cell in local index order.
    public let track: [UInt8]
    /// Trail-age plane (§5.2), `width × height` — per cell, the low 32 bits
    /// of the last visit step plus one (0 = unvisited). nil while the
    /// overlay is disabled, the region has recorded no visits yet, or a
    /// rewind cleared the plane since its last visit (review F016).
    public let ages: [UInt32]?
    /// The trail epoch `ages` belongs to: a mirror whose `trailEpoch` has
    /// moved on treats an older plane as cleared.
    public let agesEpoch: UInt64

    public init(
        origin: CellCoord, width: Int, height: Int, symbols: [UInt8], track: [UInt8],
        ages: [UInt32]?, agesEpoch: UInt64 = 0
    ) {
        self.origin = origin
        self.width = width
        self.height = height
        self.symbols = symbols
        self.track = track
        self.ages = ages
        self.agesEpoch = agesEpoch
    }

    /// Payload bytes held by this region (symbols, track bits, ages).
    public var payloadBytes: Int {
        symbols.count + track.count + (ages?.count ?? 0) * 4
    }
}

public struct SimSnapshot: Sendable {
    public let stepCount: UInt64
    public let stats: SimulationStats
    public let heads: [Head]
    public let events: [SimulationEvent]
    /// Regions touched since the requested generation.
    public let dirtyTiles: [TileSnapshot]
    /// The generation this snapshot's TILES are current through — pass it
    /// back as the next `dirtySince`. Equals the simulator's generation for
    /// a complete snapshot; older when `isPartial`.
    public let generation: UInt64
    /// True when the tile limit truncated this snapshot: more dirty tiles
    /// remain past `generation`. Pull again (yielding in between) to drain —
    /// a consumer that stalled must never be handed the whole backlog in one
    /// unbounded gulp.
    public let isPartial: Bool
    /// The trail-age epoch: bumped by every rewind (ages cannot be rewound,
    /// §5.2), so a consumer whose epoch differs clears its age planes
    /// without any tile being re-sent (review F016).
    public let trailEpoch: UInt64
}

extension Simulator {
    private func copyTile(_ coord: TileCoord, _ tile: Tile) -> TileSnapshot {
        // A plane behind the epoch was cleared by a rewind: it reads as nil
        // and is zeroed lazily on the tile's next visit (F016).
        let current = tile.agesEpoch == trailEpoch
        return TileSnapshot(
            origin: CellCoord(x: coord.tx << Tile.shift, y: coord.ty << Tile.shift),
            width: Tile.size,
            height: Tile.size,
            symbols: Array(UnsafeBufferPointer(start: tile.symbols, count: Tile.cellCount)),
            track: Array(UnsafeBufferPointer(start: tile.track, count: Tile.trackByteCount)),
            ages: current
                ? tile.ages.map { Array(UnsafeBufferPointer(start: $0, count: Tile.cellCount)) }
                : nil,
            agesEpoch: trailEpoch)
    }

    private func copyBlock(_ grid: TorusGrid, _ bx: Int, _ by: Int) -> TileSnapshot {
        let r = grid.blockRect(bx, by)
        let copy = grid.copyBlock(bx, by)
        return TileSnapshot(
            origin: CellCoord(x: r.x, y: r.y), width: r.width, height: r.height,
            symbols: copy.symbols, track: copy.track, ages: copy.ages, agesEpoch: trailEpoch)
    }

    /// Assembles a snapshot of everything that changed after `dirtySince`
    /// (pass 0 for a full snapshot). Events are the caller's to include —
    /// they are drained separately so the controller owns their delivery.
    ///
    /// `limit` bounds the tile payload: when more tiles are dirty, the
    /// oldest generations are returned first (whole generation runs, so the
    /// watermark stays exact), `isPartial` is set, and `generation` reports
    /// only how far the tiles reach — the caller pulls again to continue.
    public func snapshot(
        dirtySince: UInt64, events: [SimulationEvent] = [], limit: Int = .max
    ) -> SimSnapshot {
        // At least one tile per pull, or `entries[limit - 1]` indexes −1
        // (review F009: the app passes 2,048 or .max, so it was latent).
        let limit = max(1, limit)
        var dirty: [TileSnapshot] = []
        var isPartial = false
        var watermark = generation
        /// Applies the limit to entries ordered by generation: the oldest
        /// generations first, cut only between whole generation runs so
        /// the watermark stays exact.
        func cut<E>(_ entries: inout [E], generationOf: (E) -> UInt64) {
            guard entries.count > limit else { return }
            entries.sort { generationOf($0) < generationOf($1) }
            let cutGeneration = generationOf(entries[limit - 1])
            var cutIndex = limit
            while cutIndex < entries.count, generationOf(entries[cutIndex]) == cutGeneration {
                cutIndex += 1
            }
            if cutIndex < entries.count {
                entries.removeSubrange(cutIndex...)
                isPartial = true
                watermark = cutGeneration
            }
        }
        switch storage {
        case .sparse(let grid):
            var entries: [(coord: TileCoord, tile: Tile)] = []
            if grid.dirtyListServes(since: dirtySince) {
                // O(dirty): the list holds every tile stamped above its
                // floor, once per generation — dedupe by object (F077).
                var seen = Set<ObjectIdentifier>()
                for entry in grid.dirtyList where entry.tile.generation > dirtySince {
                    if seen.insert(ObjectIdentifier(entry.tile)).inserted {
                        entries.append(entry)
                    }
                }
            } else {
                for (coord, tile) in grid.tiles where tile.generation > dirtySince {
                    entries.append((coord, tile))
                }
            }
            cut(&entries) { $0.tile.generation }
            // The consumer is current through the watermark: the list keeps
            // only what lies past it. A partial pull leaves the rest listed.
            grid.consumeDirtyList(through: watermark, complete: watermark == generation)
            dirty = entries.map { copyTile($0.coord, $0.tile) }
            dirty.sort { ($0.origin.y, $0.origin.x) < ($1.origin.y, $1.origin.x) }
        case .torus(let grid):
            if grid.generation > dirtySince {
                var blocks: [(bx: Int, by: Int, generation: UInt64)] = []
                for by in 0..<grid.blocksHigh {
                    for bx in 0..<grid.blocksWide {
                        let g = grid.blockGeneration(bx, by)
                        if g > dirtySince { blocks.append((bx, by, g)) }
                    }
                }
                cut(&blocks) { $0.generation }
                dirty = blocks.map { copyBlock(grid, $0.bx, $0.by) }
                dirty.sort { ($0.origin.y, $0.origin.x) < ($1.origin.y, $1.origin.x) }
            }
        }
        return SimSnapshot(
            stepCount: stepCount,
            stats: stats,
            heads: heads,
            events: events,
            dirtyTiles: dirty,
            generation: watermark,
            isPartial: isPartial,
            trailEpoch: trailEpoch)
    }

    /// Copies every stored region intersecting `rect` — the re-materialise
    /// path for consumers that evicted far-away mirror payloads (§7.8
    /// memory budgets) and panned back.
    public func snapshotRegion(_ rect: CellRect) -> [TileSnapshot] {
        var result: [TileSnapshot] = []
        switch storage {
        case .sparse(let grid):
            for (coord, tile) in grid.tiles {
                // Int: the last 64-aligned column's `origin + 64` is 2³¹
                // (post-batch review of Q25).
                let originX = Int(coord.tx) << Tile.shift
                let originY = Int(coord.ty) << Tile.shift
                if originX <= Int(rect.maxX), originX + Tile.size > Int(rect.minX),
                    originY <= Int(rect.maxY), originY + Tile.size > Int(rect.minY)
                {
                    result.append(copyTile(coord, tile))
                }
            }
        case .torus(let grid):
            for by in 0..<grid.blocksHigh {
                for bx in 0..<grid.blocksWide {
                    let r = grid.blockRect(bx, by)
                    if Int(r.x) <= Int(rect.maxX), Int(r.x) + r.width > Int(rect.minX),
                        Int(r.y) <= Int(rect.maxY), Int(r.y) + r.height > Int(rect.minY)
                    {
                        result.append(copyBlock(grid, bx, by))
                    }
                }
            }
        }
        return result
    }
}
