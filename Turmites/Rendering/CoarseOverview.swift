import Metal
import TurmiteCore

/// The renderer's zoomed-out level: a 2048² density texture where one texel
/// covers `scale` × `scale` world cells (scale adapts to the visible span,
/// power of two ≥ 8). Texel r = non-blank density byte, g = track density
/// byte. Fed incrementally from dirty tiles via per-tile 8×8-cell block
/// counts, so a multi-million-cell highway stays visible at any zoom.
@MainActor
final class CoarseOverview {
    static let side = 2048
    /// Blocks per tile side: a 64×64 tile carries 8×8 counts of 8×8 cells.
    private static let blocksPerSide = 8
    private static let blockCells = 8

    let texture: MTLTexture
    private(set) var scale = 64
    /// World cell of texel (0, 0); aligned to `scale`.
    private(set) var origin = SIMD2<Int32>(0, 0)

    /// A tile's 8×8 block counts (each ≤ 64), stored inline: two heap
    /// arrays per tile ever seen cost ~350 B and two allocations per dirty
    /// tile at Max (review F178) — 128 B and none now.
    private struct TileBlocks {
        var nonBlank = SIMD64<UInt8>()  // 64 entries, 8×8 blocks in row-major order
        var track = SIMD64<UInt8>()
    }

    private var tileBlocks: [CellCoord: TileBlocks] = [:]
    /// Texels whose bytes changed since the last drain, as a rect — the
    /// renderer blits them from a staging buffer in the frame's own
    /// command buffer (review F172: `texture.replace` from the CPU raced
    /// the in-flight frame's fragment reads; the fine window took this
    /// path in M4). nil = nothing pending.
    private var dirtyTexels: (minX: Int, minY: Int, maxX: Int, maxY: Int)?
    private var uploadBuffers: [MTLBuffer?] = [nil, nil, nil]
    private var uploadBufferIndex = 0
    // Per-texel accumulated counts (CPU side) and the density bytes the
    // texture holds — all three reused in place (review F174: a rebuild
    // reallocated ~40 MB, and under fast follow it rebuilt every frame).
    private var nonBlankAccum = [UInt32](repeating: 0, count: side * side)
    private var trackAccum = [UInt32](repeating: 0, count: side * side)
    private var textureBytes = [UInt8](repeating: 0, count: side * side * 2)
    private var configured = false
    /// The camera's per-call stride, smoothed: a followed head at Max moves
    /// thousands of cells per frame, so the coverage must hold many strides
    /// inside its drift margin or every frame re-centres (F174).
    private var lastCenter: SIMD2<Double>?
    private var strideEstimate = 0.0

    // Diagnostics (headless harness).
    var debugTextureBytes: [UInt8] { textureBytes }

    init?(device: MTLDevice) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg8Uint, width: Self.side, height: Self.side, mipmapped: false)
        descriptor.usage = [.shaderRead]
        // Private: every write arrives through the blit queue (F172).
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        self.texture = texture
    }

    var hasPendingUpload: Bool { dirtyTexels != nil }

    private func markDirty(minX: Int, minY: Int, maxX: Int, maxY: Int) {
        if let d = dirtyTexels {
            dirtyTexels = (min(d.minX, minX), min(d.minY, minY), max(d.maxX, maxX), max(d.maxY, maxY))
        } else {
            dirtyTexels = (minX, minY, maxX, maxY)
        }
    }

    /// Copies the dirty texel rows into a staging buffer and blits them
    /// into the texture — called by the renderer inside its upload pass,
    /// which has already acquired a frame slot (its semaphore covers this
    /// ring too). Rows are whole-width so the copy is one memcpy.
    func drain(into blit: MTLBlitCommandEncoder, device: MTLDevice) {
        guard let d = dirtyTexels else { return }
        dirtyTexels = nil
        let rows = d.maxY - d.minY + 1
        let bytes = rows * Self.side * 2
        let slot = uploadBufferIndex
        uploadBufferIndex = (uploadBufferIndex + 1) % uploadBuffers.count
        let buffer: MTLBuffer
        if let existing = uploadBuffers[slot], existing.length >= bytes {
            buffer = existing
        } else {
            guard let fresh = device.makeBuffer(length: max(bytes, 1 << 16), options: .storageModeShared)
            else {
                // Memory pressure: keep the rect pending and retry.
                dirtyTexels = d
                return
            }
            uploadBuffers[slot] = fresh
            buffer = fresh
        }
        textureBytes.withUnsafeBytes { source in
            buffer.contents().copyMemory(
                from: source.baseAddress!.advanced(by: d.minY * Self.side * 2), byteCount: bytes)
        }
        blit.copy(
            from: buffer, sourceOffset: 0, sourceBytesPerRow: Self.side * 2,
            sourceBytesPerImage: bytes,
            sourceSize: MTLSize(width: Self.side, height: rows, depth: 1),
            to: texture, destinationSlice: 0, destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: d.minY, z: 0))
    }

    var coverageSpan: Int { Self.side * scale }

    func clear() {
        tileBlocks.removeAll(keepingCapacity: true)
        configured = false
        lastCenter = nil
        strideEstimate = 0
    }

    /// Accounts a dirty 64-aligned region — a full 64×64 tile, or a torus's
    /// edge-clipped block (F008) — updating its block counts and, when the
    /// overview is configured, the covered texels. Returns false for a
    /// region it cannot represent (larger than a tile, or unaligned) — the
    /// renderer must then keep using the fine window at every zoom.
    @discardableResult
    func account(_ tile: TileSnapshot) -> Bool {
        guard tile.width <= 64, tile.height <= 64, tile.width > 0, tile.height > 0,
            tile.origin.x & 63 == 0, tile.origin.y & 63 == 0
        else { return false }
        var blocks = TileBlocks()
        let full = tile.width == 64 && tile.height == 64
        // Manual pointer walk: this runs for every dirty tile at Max speed,
        // and the idiomatic per-cell loop is 10–30× slower in debug builds
        // (iterator + bounds machinery) — enough to starve the main thread.
        tile.symbols.withUnsafeBufferPointer { symbols in
            tile.track.withUnsafeBufferPointer { track in
                let sp = symbols.baseAddress!
                let tp = track.baseAddress!
                do {
                    do {
                        var block = 0
                        while block < 64 {
                            let cellX = (block & 7) << 3
                            let cellY = (block >> 3) << 3
                            var nonBlank: UInt16 = 0
                            var tracked: UInt16 = 0
                            var row = 0
                            if full {
                                while row < 8 {
                                    let base = (cellY + row) << 6 | cellX
                                    var i = 0
                                    while i < 8 {
                                        if sp[base + i] != 0 { nonBlank += 1 }
                                        i += 1
                                    }
                                    // The block's 8 row cells are byte-aligned
                                    // in the track plane: one popcount per row.
                                    tracked += UInt16(tp[base >> 3].nonzeroBitCount)
                                    row += 1
                                }
                            } else {
                                // A clipped block: row stride is the region's
                                // width and the track bits are not aligned.
                                while row < 8, cellY + row < tile.height {
                                    let base = (cellY + row) * tile.width + cellX
                                    var i = 0
                                    while i < 8, cellX + i < tile.width {
                                        let index = base + i
                                        if sp[index] != 0 { nonBlank += 1 }
                                        if tp[index >> 3] & (1 << (UInt8(truncatingIfNeeded: index) & 7)) != 0 {
                                            tracked += 1
                                        }
                                        i += 1
                                    }
                                    row += 1
                                }
                            }
                            blocks.nonBlank[block] = UInt8(truncatingIfNeeded: nonBlank)
                            blocks.track[block] = UInt8(truncatingIfNeeded: tracked)
                            block += 1
                        }
                    }
                }
            }
        }
        let old = tileBlocks[tile.origin]
        tileBlocks[tile.origin] = blocks
        if configured {
            applyDelta(tileOrigin: tile.origin, old: old, new: blocks)
        }
        return true
    }

    /// Chooses a scale and origin for the requested visible span (world
    /// cells) centred on `center`, rebuilding when either changes. Returns
    /// true if the overview is usable.
    func ensureCovers(span: Double, center: SIMD2<Double>) -> Bool {
        var desired = 8
        while Double(Self.side * desired) < span * 1.5, desired < 1 << 20 {
            desired <<= 1
        }
        // Stride-adaptive coverage (F174): the octave whose drift margin
        // (an eighth of the coverage) holds four smoothed strides, so a
        // fast followed head re-centres every several frames, not every
        // frame. A stride larger than half the coverage is a cut (a fit, a
        // jump), not motion — it resets the estimate rather than coarsening
        // a paused view. Going finer again waits until the current margin
        // holds sixteen strides, so a settling head does not thrash.
        if let last = lastCenter {
            let stride = max(abs(center.x - last.x), abs(center.y - last.y))
            if configured, stride > Double(Self.side * scale) / 2 {
                strideEstimate = 0
            } else {
                strideEstimate = strideEstimate * 0.8 + stride * 0.2
            }
        }
        lastCenter = center
        let spanDesired = desired
        while Double(Self.side * desired / 8) < strideEstimate * 4, desired < 1 << 20 {
            desired <<= 1
        }
        if configured, scale > desired, scale >= spanDesired,
            Double(Self.side * scale / 8) < strideEstimate * 16
        {
            desired = scale
        }
        // All of this in Int: a camera near ±2³¹ overflowed the Int32 sums
        // (and the bare Double→Int32 conversion trapped past it) — F164.
        // The origin is clamped into Int32 and kept aligned; the texel maths
        // already works in Int, so an overview hanging past the edge simply
        // has no tiles on that side.
        let halfCover = Self.side * desired / 2
        // Align to at least a tile (64) so 64-aligned tile keys land exactly
        // on probe/texel boundaries at every scale.
        let align = max(desired, 64)
        let cx = MetalGridRenderer.cellIndex(center.x)
        let cy = MetalGridRenderer.cellIndex(center.y)
        let wantedOrigin = SIMD2<Int32>(
            Int32(clamping: (cx - halfCover) & ~(align - 1)) & ~Int32(align - 1),
            Int32(clamping: (cy - halfCover) & ~(align - 1)) & ~Int32(align - 1))

        // Generous drift margin (an eighth of the coverage): re-centres and
        // their rebuilds must stay rare even while following a fast head.
        let margin = Self.side * desired / 8
        let visibleHalf = Int((span / 2).rounded(.up))
        let cover = Self.side * scale
        let originX = Int(origin.x), originY = Int(origin.y)
        let stillCovered =
            configured && desired == scale
            && cx - visibleHalf >= originX + margin && cy - visibleHalf >= originY + margin
            && cx + visibleHalf <= originX + cover - margin
            && cy + visibleHalf <= originY + cover - margin

        if !stillCovered {
            if configured, desired == scale {
                // Same octave, new origin: slide the planes and account only
                // the newly exposed strips.
                shift(to: wantedOrigin)
            } else {
                scale = desired
                origin = wantedOrigin
                rebuild()
            }
            configured = true
        }
        return true
    }

    // MARK: Internals

    private func texelIndex(worldX: Int32, worldY: Int32) -> Int? {
        let dx = Int(worldX) - Int(origin.x)
        let dy = Int(worldY) - Int(origin.y)
        guard dx >= 0, dy >= 0 else { return nil }
        let tx = dx / scale
        let ty = dy / scale
        guard tx < Self.side, ty < Self.side else { return nil }
        return ty * Self.side + tx
    }

    private func applyDelta(tileOrigin: CellCoord, old: TileBlocks?, new: TileBlocks) {
        var touched = Set<Int>()
        for by in 0..<Self.blocksPerSide {
            for bx in 0..<Self.blocksPerSide {
                let block = by * Self.blocksPerSide + bx
                let oldNB = Int(old?.nonBlank[block] ?? 0)
                let oldTR = Int(old?.track[block] ?? 0)
                let dNB = Int(new.nonBlank[block]) - oldNB
                let dTR = Int(new.track[block]) - oldTR
                guard dNB != 0 || dTR != 0 else { continue }
                guard
                    let index = texelIndex(
                        worldX: tileOrigin.x + Int32(bx * Self.blockCells),
                        worldY: tileOrigin.y + Int32(by * Self.blockCells))
                else { continue }
                nonBlankAccum[index] = UInt32(max(0, Int(nonBlankAccum[index]) + dNB))
                trackAccum[index] = UInt32(max(0, Int(trackAccum[index]) + dTR))
                touched.insert(index)
            }
        }
        guard !touched.isEmpty else { return }
        // The byte plane is the texture's source of truth; the touched
        // rect is blitted in the next frame's upload pass (F172).
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for index in touched {
            textureBytes[index << 1] = densityByte(nonBlankAccum[index])
            textureBytes[index << 1 | 1] = densityByte(trackAccum[index])
            let x = index % Self.side, y = index / Self.side
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x)
            maxY = max(maxY, y)
        }
        markDirty(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
    }

    /// 0 stays 0; any occupancy renders at a clearly visible floor, scaling
    /// with sqrt density (a thin highway line must not vanish at extreme
    /// zoom-out).
    private func densityByte(_ count: UInt32) -> UInt8 {
        guard count > 0 else { return 0 }
        let fraction = min(1.0, Double(count) / Double(scale * scale))
        return UInt8(max(56, min(255, Int(fraction.squareRoot() * 255))))
    }

    private func rebuild() {
        // Zeroed in place (memset) — index-loop zeroing of 4.2M entries
        // costs seconds in debug builds, and a reallocation churned ~40 MB
        // per rebuild (F174).
        nonBlankAccum.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        trackAccum.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        // Long runs hold hundreds of thousands of tile-block entries; when
        // the coverage holds fewer tile slots than the store holds tiles,
        // probing the coverage grid is far cheaper than iterating the dict.
        let tilesPerSide = Self.side * scale / 64
        if tilesPerSide * tilesPerSide < tileBlocks.count {
            for tileY in 0..<tilesPerSide {
                for tileX in 0..<tilesPerSide {
                    // Tile keys past ±2³¹ do not exist (an overview hanging
                    // past the edge — F164).
                    guard let x = Int32(exactly: Int(self.origin.x) + tileX * 64),
                        let y = Int32(exactly: Int(self.origin.y) + tileY * 64)
                    else { continue }
                    let origin = CellCoord(x: x, y: y)
                    if let blocks = tileBlocks[origin] {
                        accumulate(blocks, at: origin)
                    }
                }
            }
        } else {
            for (tileOrigin, blocks) in tileBlocks {
                accumulate(blocks, at: tileOrigin)
            }
        }
        textureBytes.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        refreshBytes(texelMinX: 0, texelMinY: 0, texelMaxX: Self.side - 1, texelMaxY: Self.side - 1)
        upload()
    }

    /// Recomputes the density bytes of a texel rect from the accumulators.
    private func refreshBytes(texelMinX: Int, texelMinY: Int, texelMaxX: Int, texelMaxY: Int) {
        guard texelMinX <= texelMaxX, texelMinY <= texelMaxY else { return }
        textureBytes.withUnsafeMutableBufferPointer { out in
            nonBlankAccum.withUnsafeBufferPointer { nonBlank in
                trackAccum.withUnsafeBufferPointer { tracked in
                    let op = out.baseAddress!
                    let np = nonBlank.baseAddress!
                    let tp = tracked.baseAddress!
                    var y = texelMinY
                    while y <= texelMaxY {
                        var index = y * Self.side + texelMinX
                        let end = y * Self.side + texelMaxX
                        while index <= end {
                            op[index << 1] = densityByte(np[index])
                            op[index << 1 | 1] = densityByte(tp[index])
                            index += 1
                        }
                        y += 1
                    }
                }
            }
        }
    }

    private func upload() {
        markDirty(minX: 0, minY: 0, maxX: Self.side - 1, maxY: Self.side - 1)
    }

    /// Same octave, new origin (F174): slides the accumulators and the byte
    /// plane by the texel delta — exact, because origins are aligned to
    /// max(scale, 64) so the delta is whole texels AND whole 64-cell tiles,
    /// which never straddle a strip edge — zeroes the vacated strips,
    /// accounts the tiles of the newly exposed strips, and uploads once. A
    /// delta past the coverage is a rebuild.
    private func shift(to newOrigin: SIMD2<Int32>) {
        let dx = (Int(newOrigin.x) - Int(origin.x)) / scale
        let dy = (Int(newOrigin.y) - Int(origin.y)) / scale
        guard dx != 0 || dy != 0 else { return }
        guard abs(dx) < Self.side, abs(dy) < Self.side else {
            origin = newOrigin
            rebuild()
            return
        }
        origin = newOrigin
        Self.slide(&nonBlankAccum, dx: dx, dy: dy, elementsPerTexel: 1)
        Self.slide(&trackAccum, dx: dx, dy: dy, elementsPerTexel: 1)
        Self.slide(&textureBytes, dx: dx, dy: dy, elementsPerTexel: 2)

        // The exposed strips, in texels: a vertical strip of |dx| columns
        // and a horizontal strip of |dy| rows (minus their overlap).
        let side = Self.side
        let columns: (min: Int, max: Int)? =
            dx > 0 ? (side - dx, side - 1) : dx < 0 ? (0, -dx - 1) : nil
        let rows: (min: Int, max: Int)? =
            dy > 0 ? (side - dy, side - 1) : dy < 0 ? (0, -dy - 1) : nil
        if let columns {
            accountTiles(texelMinX: columns.min, texelMinY: 0, texelMaxX: columns.max, texelMaxY: side - 1)
            refreshBytes(texelMinX: columns.min, texelMinY: 0, texelMaxX: columns.max, texelMaxY: side - 1)
        }
        if let rows {
            let keptMinX = dx > 0 ? 0 : (dx < 0 ? -dx : 0)
            let keptMaxX = dx > 0 ? side - dx - 1 : side - 1
            accountTiles(texelMinX: keptMinX, texelMinY: rows.min, texelMaxX: keptMaxX, texelMaxY: rows.max)
            refreshBytes(texelMinX: keptMinX, texelMinY: rows.min, texelMaxX: keptMaxX, texelMaxY: rows.max)
        }
        upload()
    }

    /// Accounts every stored tile whose cells lie in the texel rect.
    private func accountTiles(texelMinX: Int, texelMinY: Int, texelMaxX: Int, texelMaxY: Int) {
        guard texelMinX <= texelMaxX, texelMinY <= texelMaxY else { return }
        let cellMinX = Int(origin.x) + texelMinX * scale
        let cellMaxX = Int(origin.x) + (texelMaxX + 1) * scale - 1
        let cellMinY = Int(origin.y) + texelMinY * scale
        let cellMaxY = Int(origin.y) + (texelMaxY + 1) * scale - 1
        var tileY = cellMinY & ~63
        while tileY <= cellMaxY {
            var tileX = cellMinX & ~63
            while tileX <= cellMaxX {
                if let x = Int32(exactly: tileX), let y = Int32(exactly: tileY) {
                    let tileOrigin = CellCoord(x: x, y: y)
                    if let blocks = tileBlocks[tileOrigin] {
                        accumulate(blocks, at: tileOrigin)
                    }
                }
                tileX += 64
            }
            tileY += 64
        }
    }

    /// new[x, y] = old[x + dx, y + dy] over a side×side plane of
    /// `elementsPerTexel` elements per texel; vacated cells are zeroed.
    private static func slide<T: FixedWidthInteger>(
        _ plane: inout [T], dx: Int, dy: Int, elementsPerTexel k: Int
    ) {
        let side = Self.side
        let rowElements = side * k
        let keptColumns = side - abs(dx)
        plane.withUnsafeMutableBufferPointer { buffer in
            let base = UnsafeMutableRawPointer(buffer.baseAddress!)
            let elementSize = MemoryLayout<T>.stride
            func rowPointer(_ y: Int) -> UnsafeMutableRawPointer {
                base.advanced(by: y * rowElements * elementSize)
            }
            let sourceColumn = max(dx, 0) * k, destColumn = max(-dx, 0) * k
            let keptBytes = keptColumns * k * elementSize
            // Rows: when the source row is ahead (dy > 0) copy ascending,
            // otherwise descending, so in-place rows never overwrite a
            // source still to be read.
            let ys: [Int] = dy >= 0 ? Array(0..<side) : Array((0..<side).reversed())
            for y in ys {
                let sourceY = y + dy
                let dest = rowPointer(y)
                if sourceY >= 0, sourceY < side {
                    let source = rowPointer(sourceY)
                    dest.advanced(by: destColumn * elementSize)
                        .copyMemory(from: source.advanced(by: sourceColumn * elementSize), byteCount: keptBytes)
                    // Vacated columns of this row.
                    if dx > 0 {
                        dest.advanced(by: keptColumns * k * elementSize)
                            .initializeMemory(as: UInt8.self, repeating: 0, count: dx * k * elementSize)
                    } else if dx < 0 {
                        dest.initializeMemory(as: UInt8.self, repeating: 0, count: -dx * k * elementSize)
                    }
                } else {
                    dest.initializeMemory(as: UInt8.self, repeating: 0, count: rowElements * elementSize)
                }
            }
        }
    }

    private func accumulate(_ blocks: TileBlocks, at tileOrigin: CellCoord) {
        for by in 0..<Self.blocksPerSide {
            for bx in 0..<Self.blocksPerSide {
                let block = by * Self.blocksPerSide + bx
                let nb = UInt32(blocks.nonBlank[block])
                let tr = UInt32(blocks.track[block])
                guard nb != 0 || tr != 0 else { continue }
                guard
                    let index = texelIndex(
                        worldX: tileOrigin.x + Int32(bx * Self.blockCells),
                        worldY: tileOrigin.y + Int32(by * Self.blockCells))
                else { continue }
                nonBlankAccum[index] += nb
                trackAccum[index] += tr
            }
        }
    }
}
