// World checkpointing — serialize a running simulator's complete dynamical
// state (rule, step, heads, counters, every cell's symbol + track plane) to
// a byte stream (and a file), and reconstruct a simulator that continues
// bit-identically. Built for multi-day headless hunts (a deterministic run
// should never need replaying from step 0 twice) and, since document format
// v3, carried inside `.turmite` documents as their saved state (QUESTIONS.md
// Q29); the undo ring and detectors are NOT part of the format — step-back
// history restarts empty (algebraic reversal for reversible single-head
// rules resumes seamlessly regardless), and detectors re-attach and
// re-prime within one ring fill. Undrained pendingEvents are also NOT
// serialized — drain events before checkpointing (the hunt loop drains
// every batch), or the queue's contents are lost. Trail-age planes are not
// serialized (§5.2 overlay state is presentation, not dynamics).
//
// Format v1 ("TMK" + 1) serializes the sparse (infinite-topology) grid as
// sorted 64×64 tiles and is what every infinite world still writes, byte
// for byte — the hunts' checkpoints and their continuity byte-compare are
// untouched. Format v2 ("TMK" + 2) carries a torus: width and height follow
// the magic, then the same header, then the flat symbol buffer and track
// plane. A reader accepts both, and checks the header's counters against
// the grid it reads (v3 review): the step is bounded, the halted and
// spawned counts by the id space, and the per-symbol and visited counts
// must equal the grid's own census.

import Foundation

public enum CheckpointError: Error, Equatable {
    /// Kept for API stability: since format v2 every topology serializes.
    case unsupportedTopology
    /// The data is truncated or structurally invalid.
    case malformed
    /// The trailing checksum does not match the payload (corrupt data).
    case checksumMismatch
    /// The format/version marker is not one this build reads.
    case unsupportedVersion(UInt32)
}

extension Simulator {
    /// Format markers: "TMK" + version byte.
    private static let checkpointMagicV1: UInt32 = 0x544D_4B01
    private static let checkpointMagicV2: UInt32 = 0x544D_4B02

    /// The deepest step a checkpoint may claim: 2⁶² is five orders of
    /// magnitude past the 10¹³ hunt target, and every `Double(step) * 1.05`
    /// back-conversion in the detectors' growth schedule stays representable
    /// (a crafted step near 2⁶⁴ trapped there the moment detectors attached
    /// — v3 review).
    static let maxCheckpointStep: UInt64 = 1 << 62

    /// The serialized size to within a few hundred bytes, without
    /// serializing — what a document writer compares against its valve
    /// before paying for the bytes (Q29).
    public var checkpointByteEstimate: Int {
        let header = 96 + rule.table.count * 80 + heads.count * 14 + symbolCounts.count * 8
        switch storage {
        case .sparse(let grid):
            return header + grid.tiles.count * (8 + Tile.cellCount + Tile.trackByteCount)
        case .torus(let grid):
            let cells = Int(grid.width) * Int(grid.height)
            return header + 8 + cells + (cells + 7) / 8
        }
    }

    /// The complete dynamical state as a byte stream; `restoreCheckpoint`
    /// reconstructs a simulator whose future evolution is bit-identical to
    /// this one's (digest-verified in CheckpointTests). A deterministic
    /// function of the state: same world ⇒ identical bytes (the hunt tool's
    /// continuity smoke test byte-compares files; the autosave's change key
    /// relies on it too).
    public func checkpointData() throws -> Data {
        // Sorted keys: the rule JSON must be a deterministic function of
        // the rule.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let ruleJSON = try encoder.encode(rule)

        var data = Data()
        switch storage {
        case .sparse(let grid):
            let tiles = grid.tiles
            data.reserveCapacity(
                64 + ruleJSON.count + heads.count * 14
                    + tiles.count * (8 + Tile.cellCount + Tile.trackByteCount)
                    + symbolCounts.count * 8)
            data.appendLE(Self.checkpointMagicV1)
            appendCheckpointHeader(to: &data, ruleJSON: ruleJSON)
            data.appendLE(UInt32(tiles.count))
            // Sorted for a deterministic byte stream (same state ⇒ same file).
            for (coord, tile) in tiles.sorted(by: { $0.key < $1.key }) {
                data.appendLE(UInt32(bitPattern: coord.tx))
                data.appendLE(UInt32(bitPattern: coord.ty))
                data.append(UnsafeBufferPointer(start: tile.symbols, count: Tile.cellCount))
                data.append(UnsafeBufferPointer(start: tile.track, count: Tile.trackByteCount))
            }
        case .torus(let grid):
            let buffers = grid.copyBuffers()
            data.reserveCapacity(
                80 + ruleJSON.count + heads.count * 14 + buffers.symbols.count
                    + buffers.track.count + symbolCounts.count * 8)
            data.appendLE(Self.checkpointMagicV2)
            data.appendLE(UInt32(grid.width))
            data.appendLE(UInt32(grid.height))
            appendCheckpointHeader(to: &data, ruleJSON: ruleJSON)
            data.append(contentsOf: buffers.symbols)
            data.append(contentsOf: buffers.track)
        }
        data.appendLE(Self.checksum(of: data))
        return data
    }

    /// Writes the complete dynamical state to `url` atomically.
    public func writeCheckpoint(to url: URL) throws {
        try checkpointData().write(to: url, options: .atomic)
    }

    /// The header both formats share: rule, step, cap, heads, the initial
    /// first head, the counters and the track box.
    private func appendCheckpointHeader(to data: inout Data, ruleJSON: Data) {
        data.appendLE(UInt32(ruleJSON.count))
        data.append(ruleJSON)
        data.appendLE(stepCount)
        // headCap gates spawns, so it is dynamical state (review): restore
        // adopts the writer's cap, never the caller's.
        data.appendLE(UInt64(headCap))
        data.appendLE(UInt32(heads.count))
        for head in heads {
            data.appendHead(head)
        }
        data.appendLE(UInt8(initialFirstHead == nil ? 0 : 1))
        if let first = initialFirstHead {
            data.appendHead(first)
        }
        data.appendLE(Int64(distinctCellsVisited))
        data.appendLE(Int64(haltedHeadCount))
        data.appendLE(Int64(spawnedHeadCount))
        data.appendLE(nextHeadID)
        data.appendLE(UInt32(symbolCounts.count))
        for count in symbolCounts {
            data.appendLE(Int64(count))
        }
        data.appendLE(UInt8(trackBoundingBox == nil ? 0 : 1))
        if let box = trackBoundingBox {
            data.appendLE(UInt32(bitPattern: box.minX))
            data.appendLE(UInt32(bitPattern: box.minY))
            data.appendLE(UInt32(bitPattern: box.maxX))
            data.appendLE(UInt32(bitPattern: box.maxY))
        }
    }

    /// Reconstructs a simulator from a checkpoint file written by
    /// `writeCheckpoint(to:)`. Detectors are not attached; step-back
    /// history starts empty.
    public static func restoreCheckpoint(
        from url: URL, undoCapacity: Int = 1 << 24
    ) throws -> Simulator {
        try restoreCheckpoint(from: try Data(contentsOf: url), undoCapacity: undoCapacity)
    }

    /// Reconstructs a simulator from checkpoint bytes (`checkpointData()`),
    /// format v1 or v2. Every field is validated before it is adopted —
    /// magnitudes bounded, the head and symbol counters checked against the
    /// grid itself — so a checksum-valid crafted stream throws
    /// `CheckpointError`, never traps, and an accepted world is safe to
    /// step, digest, serialize and attach detectors to (v3 review).
    ///
    /// `capAnnounced` is the writer's cap-episode latch when the caller has
    /// it (a `.turmite` document carries it beside the checkpoint — Q29);
    /// nil derives it from the population, which is right whenever the
    /// writer had already announced the episode but swallows the first
    /// announcement of a population that reached the cap by a successful
    /// spawn. The latches are not part of the frozen byte formats.
    public static func restoreCheckpoint(
        from data: Data, undoCapacity: Int = 1 << 24, capAnnounced: Bool? = nil
    ) throws -> Simulator {
        guard data.count > 12 else { throw CheckpointError.malformed }
        var cursor = CheckpointCursor(data: data.prefix(data.count - 8))
        var sumCursor = CheckpointCursor(data: data.suffix(8))
        let storedSum: UInt64 = try sumCursor.readLE()
        guard checksum(of: data.prefix(data.count - 8)) == storedSum else {
            throw CheckpointError.checksumMismatch
        }

        let magic: UInt32 = try cursor.readLE()
        let topology: Topology
        switch magic {
        case checkpointMagicV1:
            topology = .infinite
        case checkpointMagicV2:
            let width = Int(try cursor.readLE() as UInt32)
            let height = Int(try cursor.readLE() as UInt32)
            let candidate = Topology.torus(width: width, height: height)
            guard candidate.isValid else { throw CheckpointError.malformed }
            topology = candidate
        default:
            throw CheckpointError.unsupportedVersion(magic)
        }
        let header = try readCheckpointHeader(&cursor)
        let rule = header.rule
        // In Int: `UInt8(clamping: 256)` is 255, which refused the legal
        // symbol 255 of a 256-symbol rule (review F031).
        let symbolLimit = rule.symbolCount
        let heads = header.heads
        let simulator: Simulator
        // The grid's own census — per-symbol cell counts and set track
        // bits — gathered in the pass that range-checks the symbols. The
        // header's counters must agree with it: a crafted count of 2⁶²
        // restored cleanly and trapped in `nonBlankCellCount`'s sum at the
        // first save point (v3 review).
        var histogram = [Int](repeating: 0, count: symbolLimit)
        var visited = 0

        switch topology {
        case .infinite:
            let tileCount = Int(try cursor.readLE() as UInt32)
            // Bound by the bytes actually present BEFORE reserving: a crafted
            // count of 2^32-1 would otherwise attempt a ~100 GB dictionary
            // reservation instead of throwing (review).
            let tileBytes = 8 + Tile.cellCount + Tile.trackByteCount
            guard tileCount >= 0, tileCount <= cursor.remainingBytes / tileBytes else {
                throw CheckpointError.malformed
            }
            var tiles: [TileCoord: Tile] = [:]
            tiles.reserveCapacity(tileCount)
            for _ in 0..<tileCount {
                let tx = Int32(bitPattern: try cursor.readLE())
                let ty = Int32(bitPattern: try cursor.readLE())
                let tile = Tile()
                try cursor.readBytes(into: tile.symbols, count: Tile.cellCount)
                try cursor.readBytes(into: tile.track, count: Tile.trackByteCount)
                // Symbol bytes must be in range for the rule, or stepping the
                // restored world traps in the compiled table (review).
                try Self.census(
                    symbols: UnsafeBufferPointer(start: tile.symbols, count: Tile.cellCount),
                    track: UnsafeBufferPointer(start: tile.track, count: Tile.trackByteCount),
                    symbolLimit: symbolLimit, into: &histogram, visited: &visited)
                tile.generation = 1
                // The writer emits each tile once, in key order.
                guard tiles.updateValue(tile, forKey: TileCoord(tx: tx, ty: ty)) == nil else {
                    throw CheckpointError.malformed
                }
            }
            simulator = try Simulator(
                rule: rule, cells: [:], heads: heads.isEmpty ? [.initial] : heads,
                topology: .infinite, headCap: header.headCap, undoCapacity: undoCapacity)
            // (A dead reversible-rule checkpoint restores through the
            // single-head init path and keeps algebraic reversal; stepBack on
            // an empty head list is guarded in Reversal.swift.)
            guard case .sparse(let grid) = simulator.storage else {
                throw CheckpointError.unsupportedTopology
            }
            grid.replaceTiles(tiles)

        case .torus(let width, let height):
            // Every live head indexes the flat buffers: a position outside
            // the torus would read past them. The home head too: the Truchet
            // contour walk starts at its cell (v3 review — the init wraps
            // every head, so a legitimate file never has one outside).
            let inside = { (head: Head) in
                head.position.x >= 0 && Int(head.position.x) < width
                    && head.position.y >= 0 && Int(head.position.y) < height
            }
            guard heads.allSatisfy(inside), header.initialFirst.map(inside) ?? true else {
                throw CheckpointError.malformed
            }
            // The track box too: the torus entropy pass walks it straight
            // through the flat buffers (Measures.swift), and every box the
            // engine unions lies inside the torus — `noteVisit` only ever
            // sees wrapped coordinates (v3 fix-layer review: a crafted box
            // restored cleanly and trapped the Measure tab).
            if let box = header.box {
                guard box.minX >= 0, Int(box.maxX) < width, box.minY >= 0, Int(box.maxY) < height
                else { throw CheckpointError.malformed }
            }
            let cells = width * height
            let trackBytes = (cells + 7) / 8
            // The buffers are the rest of the payload, exactly.
            guard cursor.remainingBytes == cells + trackBytes else {
                throw CheckpointError.malformed
            }
            var symbols = [UInt8](repeating: 0, count: cells)
            try symbols.withUnsafeMutableBufferPointer { buffer in
                try cursor.readBytes(into: buffer.baseAddress!, count: cells)
            }
            var track = [UInt8](repeating: 0, count: trackBytes)
            try track.withUnsafeMutableBufferPointer { buffer in
                try cursor.readBytes(into: buffer.baseAddress!, count: trackBytes)
            }
            // The bits past the last cell are never set by the writer.
            if cells % 8 != 0 {
                guard track[trackBytes - 1] & ~UInt8((1 << (cells % 8)) - 1) == 0 else {
                    throw CheckpointError.malformed
                }
            }
            try symbols.withUnsafeBufferPointer { symbolBuffer in
                try track.withUnsafeBufferPointer { trackBuffer in
                    try Self.census(
                        symbols: symbolBuffer, track: trackBuffer, symbolLimit: symbolLimit,
                        into: &histogram, visited: &visited)
                }
            }
            simulator = try Simulator(
                rule: rule, cells: [:], heads: heads.isEmpty ? [.initial] : heads,
                topology: topology, headCap: header.headCap, undoCapacity: undoCapacity)
            guard case .torus(let grid) = simulator.storage,
                grid.replace(symbols: symbols, track: track)
            else { throw CheckpointError.malformed }
        }

        // Blank cells are never counted (`SimulationStats.nonBlankCellCounts`
        // keeps index 0 at zero); otherwise the counters ARE the grid's.
        histogram[0] = 0
        guard header.symbolCounts == histogram, header.visited == visited else {
            throw CheckpointError.malformed
        }

        simulator.heads = heads
        simulator.stepCount = header.stepCount
        simulator.initialFirstHead = header.initialFirst
        simulator.distinctCellsVisited = header.visited
        simulator.haltedHeadCount = header.halted
        simulator.spawnedHeadCount = header.spawned
        simulator.nextHeadID = header.nextID
        simulator.symbolCounts = header.symbolCounts
        simulator.trackBoundingBox = header.box
        // The episode latches are not serialized (the v1 layout is frozen).
        // The cap latch is the writer's when the caller carries it (Q29);
        // derived, it follows the population — a population at the cap is
        // taken to be inside an episode the writer already announced. The
        // id-space latch is derived only: it needs 2³² spawns to matter,
        // and the one direction the derivation misses (a spawn landing
        // `nextHeadID` exactly on the limit) is as unreachable.
        simulator.capAnnounced = capAnnounced ?? (heads.count >= header.headCap)
        simulator.idExhaustionAnnounced = header.nextID == .max
        return simulator
    }

    /// One pass over a symbol plane and its track plane: refuses a symbol
    /// past the rule and accumulates the per-symbol census and the visited
    /// count the header must agree with.
    private static func census(
        symbols: UnsafeBufferPointer<UInt8>, track: UnsafeBufferPointer<UInt8>,
        symbolLimit: Int, into histogram: inout [Int], visited: inout Int
    ) throws {
        try histogram.withUnsafeMutableBufferPointer { counts in
            for symbol in symbols {
                let s = Int(symbol)
                guard s < symbolLimit else { throw CheckpointError.malformed }
                counts[s] += 1
            }
        }
        visited += trackBitCount(track)
    }

    /// Set bits in a track plane, a word at a time.
    private static func trackBitCount(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        let raw = UnsafeRawBufferPointer(bytes)
        var count = 0
        var offset = 0
        while offset + 8 <= raw.count {
            count += raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self).nonzeroBitCount
            offset += 8
        }
        while offset < raw.count {
            count += raw[offset].nonzeroBitCount
            offset += 1
        }
        return count
    }

    private struct CheckpointHeader {
        var rule: MachineRule
        var stepCount: UInt64
        var headCap: Int
        var heads: [Head]
        var initialFirst: Head?
        var visited: Int
        var halted: Int
        var spawned: Int
        var nextID: UInt32
        var symbolCounts: [Int]
        var box: CellRect?
    }

    private static func readCheckpointHeader(_ cursor: inout CheckpointCursor) throws -> CheckpointHeader {
        let ruleLength = Int(try cursor.readLE() as UInt32)
        let ruleJSON = try cursor.readData(ruleLength)
        let rule: MachineRule
        do {
            let decoded = try JSONDecoder().decode(MachineRule.self, from: ruleJSON)
            // Re-validate through the throwing initializer: the synthesized
            // Codable path skips it, and a checksum-valid crafted file with an
            // inconsistent table would otherwise trap mid-step (review).
            rule = try MachineRule(
                stateCount: decoded.stateCount, symbolCount: decoded.symbolCount,
                table: decoded.table)
        } catch {
            // A damaged rule is a malformed stream like any other field (the
            // mutation fuzz surfaced bare DecodingErrors escaping here).
            throw CheckpointError.malformed
        }
        let stepCount: UInt64 = try cursor.readLE()
        guard stepCount <= maxCheckpointStep else { throw CheckpointError.malformed }
        // Range-checked as UInt64 BEFORE narrowing: `Int(UInt64.max)`
        // trapped ahead of the guard (review F033/F084).
        let rawCap: UInt64 = try cursor.readLE()
        guard rawCap >= 1, rawCap <= 1 << 32 else { throw CheckpointError.malformed }
        let headCap = Int(rawCap)
        let headCount = Int(try cursor.readLE() as UInt32)
        guard headCount <= headCap else { throw CheckpointError.malformed }
        var heads: [Head] = []
        heads.reserveCapacity(headCount)
        for _ in 0..<headCount {
            heads.append(try cursor.readHead())
        }
        // The engine's ascending-id invariant (mergeByID, the detector
        // rings' realignment, per-head attribution): a crafted file with
        // out-of-order or duplicate ids restored to silently wrong state
        // (review F041/F034).
        guard zip(heads, heads.dropFirst()).allSatisfy({ $0.id < $1.id }) else {
            throw CheckpointError.malformed
        }
        // Head states index the compiled table.
        guard heads.allSatisfy({ $0.state >= 1 && Int($0.state) <= rule.stateCount }) else {
            throw CheckpointError.malformed
        }
        let hasFirst: UInt8 = try cursor.readLE()
        guard hasFirst <= 1 else { throw CheckpointError.malformed }
        let initialFirst: Head? = hasFirst == 1 ? try cursor.readHead() : nil
        // The home head's state indexes the table like a live head's (the
        // Truchet support reads it); its position is checked against the
        // torus by the caller, which knows the topology (v3 review).
        if let first = initialFirst {
            guard first.state >= 1, Int(first.state) <= rule.stateCount else {
                throw CheckpointError.malformed
            }
        }
        let visited = Int(try cursor.readLE() as Int64)
        let halted = Int(try cursor.readLE() as Int64)
        let spawned = Int(try cursor.readLE() as Int64)
        guard visited >= 0, halted >= 0, spawned >= 0 else { throw CheckpointError.malformed }
        let nextID: UInt32 = try cursor.readLE()
        // nextID may exceed the last id + 1 (halted heads leave gaps); an
        // empty head list (a dead world) accepts any value.
        guard heads.last.map({ nextID > $0.id }) ?? true else { throw CheckpointError.malformed }
        // Every head that ever existed carried an id below nextID, so the
        // halted and spawned counts are bounded by it — an Int64.max counter
        // would trap at its next `+= 1` (v3 review). The visited count and
        // the symbol counts are checked against the grid by the caller.
        guard halted <= Int(nextID), spawned <= Int(nextID) else { throw CheckpointError.malformed }
        let symbolCountCount = Int(try cursor.readLE() as UInt32)
        guard symbolCountCount == rule.symbolCount else {
            throw CheckpointError.malformed
        }
        var symbolCounts: [Int] = []
        for _ in 0..<symbolCountCount {
            let count = Int(try cursor.readLE() as Int64)
            guard count >= 0 else { throw CheckpointError.malformed }
            symbolCounts.append(count)
        }
        let hasBox: UInt8 = try cursor.readLE()
        guard hasBox <= 1 else { throw CheckpointError.malformed }
        var box: CellRect?
        if hasBox == 1 {
            let candidate = CellRect(
                minX: Int32(bitPattern: try cursor.readLE()),
                minY: Int32(bitPattern: try cursor.readLE()),
                maxX: Int32(bitPattern: try cursor.readLE()),
                maxY: Int32(bitPattern: try cursor.readLE()))
            guard candidate.minX <= candidate.maxX, candidate.minY <= candidate.maxY else {
                throw CheckpointError.malformed
            }
            box = candidate
        }
        return CheckpointHeader(
            rule: rule, stepCount: stepCount, headCap: headCap, heads: heads,
            initialFirst: initialFirst, visited: visited, halted: halted, spawned: spawned,
            nextID: nextID, symbolCounts: symbolCounts, box: box)
    }

    /// FNV-1a 64 over the payload, word-at-a-time.
    private static func checksum(of data: Data) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for byte in raw {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
            }
        }
        return hash
    }
}

// MARK: Byte-stream helpers

extension Data {
    fileprivate mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func appendHead(_ head: Head) {
        appendLE(head.id)
        appendLE(UInt32(bitPattern: head.position.x))
        appendLE(UInt32(bitPattern: head.position.y))
        appendLE(head.direction.rawValue)
        appendLE(head.state)
    }
}

private struct CheckpointCursor {
    let data: Data
    var offset: Int

    init(data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var remainingBytes: Int { data.endIndex - offset }

    mutating func readLE<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard offset + size <= data.endIndex else { throw CheckpointError.malformed }
        var value: T = 0
        _ = withUnsafeMutableBytes(of: &value) {
            data.copyBytes(to: $0, from: offset..<(offset + size))
        }
        offset += size
        return T(littleEndian: value)
    }

    mutating func readData(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.endIndex else {
            throw CheckpointError.malformed
        }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }

    mutating func readBytes(into pointer: UnsafeMutablePointer<UInt8>, count: Int) throws {
        guard offset + count <= data.endIndex else { throw CheckpointError.malformed }
        data.copyBytes(
            to: UnsafeMutableBufferPointer(start: pointer, count: count),
            from: offset..<(offset + count))
        offset += count
    }

    mutating func readHead() throws -> Head {
        let id: UInt32 = try readLE()
        let x = Int32(bitPattern: try readLE() as UInt32)
        let y = Int32(bitPattern: try readLE() as UInt32)
        let directionRaw: UInt8 = try readLE()
        let state: UInt8 = try readLE()
        guard let direction = Direction(rawValue: directionRaw) else {
            throw CheckpointError.malformed
        }
        return Head(
            id: id, position: CellCoord(x: x, y: y), direction: direction, state: state)
    }
}
